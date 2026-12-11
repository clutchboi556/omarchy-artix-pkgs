#!/bin/bash
# ci/build.sh -- build packages.txt for this host's arch inside a clean Artix
# root and stage an updated pacman repo for ci/publish.sh.
#
# Runs as root on an aarch64 host (the GitHub ubuntu-24.04-arm runner), against
# Armtix, or on an x86_64 host (ubuntu-24.04), against Artix. Inputs:
#   out/current/omarchy-artix.db.tar.gz   the published db, if there is one
#   PKG_SIGNING_KEY                        armored secret key (optional locally)
#   FORCE=true                             rebuild even when the version is published
#   REBUILD="a b"                          rebuild just these recipes (packages.txt
#                                          names, space or comma separated)
#   OMARTIX_MIRROR                         the gated Artix/Armtix snapshot to build
#                                          against (default mirror.omartix.org)
# Outputs, in out/:
#   publish/   new packages + .sig, and the rebuilt db/files archives
#   stale      release assets that the new db no longer references
#   failed     packages that did not build (the job fails after publishing the rest)
#
# ⚠ WHY ARMTIX AND NOT AN ARCH LINUX ARM CONTAINER. The packages are linked
#   against whatever Qt, ffmpeg and tesseract the build root has. Build them
#   against a different distribution's versions and they install fine and then
#   fail to start on the uConsole. The root is Armtix's own dinit image, updated
#   to the current repos, so it matches what an updated box runs. On x86_64 the
#   same reasoning picks Artix's own dinit image.
set -euo pipefail

ARCH=$(uname -m)

HERE=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=ci/retry.sh
source "$HERE/ci/retry.sh"
ROOT=${ROOT:-/armtix}
OUT=${OUT:-$HERE/out}
# ⚠ armtix.artixlinux.org is behind Cloudflare, which answers GitHub's runners
#   with 403. armtixlinux.org serves the same images from plain nginx.
#   (Packages, on both arches, come from OMARTIX_MIRROR below.)
IMAGE_MIRRORS=(https://armtixlinux.org/images https://armtix.artixlinux.org/images)
# ARMTIX_MIRROR: our own mirror (pve2 CT 117, omarchy-artix-mirror), reached
#   over Tailscale when the workflow's tailnet step ran; used for the root
#   image only (unreachable: Armtix as above). The image has no two-mirror
#   record yet, so it comes from the unverified tier, checked against that
#   mirror's sha256sums exactly as a direct download is.
if [[ $ARCH == aarch64 && -n ${ARMTIX_MIRROR:-} ]]; then
  if curl -fsS --max-time 20 -o /dev/null "$ARMTIX_MIRROR/status.json"; then
    echo "Armtix: using $ARMTIX_MIRROR first"
    IMAGE_MIRRORS=("$ARMTIX_MIRROR/unverified/images" "${IMAGE_MIRRORS[@]}")
  else
    echo "Armtix: $ARMTIX_MIRROR did not answer; using Armtix's own mirrors"
  fi
fi
# OMARTIX_MIRROR: the gated snapshot the boxes install from (omartix-mirror,
#   Cloudflare R2), and the ONLY package server in the build root, on both
#   arches. Building against live Artix linked hyprland 0.57.2-3 to Artix's
#   brand-new libhyprgraphics.so=7 while the snapshot was held on .so=6
#   (2026-12-07): no box could install it. What we publish has to resolve
#   against what the boxes see, so no fallback to live mirrors either; if R2
#   is down the build fails, as the boxes' updates would. ARMTIX_MIRROR /
#   IMAGE_MIRRORS above still supply the aarch64 root image.
OMARTIX_MIRROR=${OMARTIX_MIRROR:-'https://mirror.omartix.org/artix/$repo/os/$arch'}
# The repo CI publishes to. Every build lands in the TESTING channel; a box on
# stable gets it only after ci/promote.sh copies that snapshot to omartix-<arch>.
REPO=${REPO:-omartix-testing}
TAG=${TAG:-$REPO-$ARCH}
OMARCHY_PKGS=https://github.com/omacom/omarchy-pkgs.git
# `mirror` entries: omarchy's own published builds, the channel the boxes'
# omarchy-artix-repo installed them from. Its database is unsigned; each
# package's .sig is checked against keys/omarchy.asc (pinned below).
OMARCHY_REPO=https://pkgs.omarchy.org/${OMARCHY_CHANNEL:-edge}/$ARCH
OMARCHY_FPR=40DFB630FF42BCFFB047046CF0134EE680CAC571
# Recipes not yet started after this many minutes are left for the next run
# (their published copies stay), so a run with many new builds publishes what
# it finished instead of hitting the job's 240-minute timeout with nothing.
BUILD_BUDGET_MIN=${BUILD_BUDGET_MIN:-180}
# Arch's official recipes (never the AUR), one git repo per package.
ARCH_PKGS=https://gitlab.archlinux.org/archlinux/packaging/packages
PUBLISHED=https://github.com/${GITHUB_REPOSITORY:-clutchboi556/omarchy-artix-pkgs}/releases/download/$TAG
# x86_64: Artix publishes no rootfs tarball, only this image (amd64 only).
ARTIX_IMAGE=docker.io/artixlinux/artixlinux:base-dinit

[[ $ARCH == aarch64 || $ARCH == x86_64 ]] || { echo "build.sh: no build root for $ARCH" >&2; exit 1; }
(( EUID == 0 )) || { echo "build.sh: run as root" >&2; exit 1; }
mkdir -p "$OUT/publish" "$OUT/current"
: >"$OUT/stale"; : >"$OUT/failed"

inroot() { chroot "$ROOT" /usr/bin/env -i PATH=/usr/bin HOME=/root LANG=C.UTF-8 TERM=dumb "$@"; }
# MAKEPKG_GIT_CONFIG: makepkg (7.x) clones with GIT_CONFIG_GLOBAL=/dev/null and
# reads only this file, so the omarchy-artix token rule below must live here,
# not in ~/.gitconfig. A missing file is fine.
asbuilder() { chroot "$ROOT" /usr/bin/env -i PATH=/usr/bin HOME=/home/builder LANG=C.UTF-8 TERM=dumb \
  MAKEPKG_GIT_CONFIG=/home/builder/makepkg-gitconfig \
  /usr/bin/setpriv --reuid=builder --regid=builder --init-groups -- /bin/bash -c "$1"; }

# ── 1. the build root ──────────────────────────────────────────────────────
echo "::group::Armtix root"
if [[ ! -x $ROOT/usr/bin/pacman && $ARCH == x86_64 ]]; then
  docker pull -q "$ARTIX_IMAGE"
  echo "image: $(docker image inspect --format '{{index .RepoDigests 0}}' "$ARTIX_IMAGE")"
  cid=$(docker create "$ARTIX_IMAGE" /bin/true)
  mkdir -p "$ROOT"
  docker export "$cid" | tar -xp -C "$ROOT" --numeric-owner
  docker rm -f "$cid" >/dev/null
elif [[ ! -x $ROOT/usr/bin/pacman ]]; then
  # Each mirror gets a few tries (a reset mid-download is what usually goes
  # wrong, and curl's own --retry skips those without --retry-all-errors);
  # one that still fails, or serves a bad checksum, hands over to the next.
  got=""
  for IMAGES in "${IMAGE_MIRRORS[@]}"; do
    line=$(retry -n 3 curl -fsSL --max-time 60 "$IMAGES/sha256sums" | grep -E ' armtix-dinit-[0-9]+\.tar\.xz$' | sort -k2 | tail -1) || continue
    [[ -n $line ]] || continue
    img=${line##* }
    echo "image: $IMAGES/$img"
    if retry -n 3 curl -fsSL --retry 3 --retry-all-errors --connect-timeout 20 -o "/tmp/$img" "$IMAGES/$img" \
      && (cd /tmp && sha256sum -c - <<<"$line"); then
      got=1
      break
    fi
    echo "image from $IMAGES failed; trying the next mirror" >&2
    rm -f "/tmp/$img"
  done
  [[ -n $got ]] || { echo "no Armtix image mirror delivered a verified image" >&2; exit 1; }
  mkdir -p "$ROOT"
  tar -xpf "/tmp/$img" -C "$ROOT" --numeric-owner
  # Tolerate an image wrapped in one top-level directory.
  if [[ ! -e $ROOT/usr ]] && [[ $(ls "$ROOT" | wc -l) == 1 ]]; then
    sub=$ROOT/$(ls "$ROOT"); mv "$sub"/* "$sub"/.[!.]* "$ROOT"/ 2>/dev/null || true; rmdir "$sub"
  fi
fi
# The root must be a mount point itself: pacman's CheckSpace looks up the mount
# holding its cachedir and aborts with "not enough free disk space" when it
# cannot. arch-chroot does the same self-bind.
mountpoint -q "$ROOT" || mount --bind "$ROOT" "$ROOT"
for m in dev sys; do mountpoint -q "$ROOT/$m" || mount --rbind "/$m" "$ROOT/$m"; done
mountpoint -q "$ROOT/proc" || mount -t proc proc "$ROOT/proc"
# The runner's /etc/resolv.conf points at systemd-resolved's stub; the real
# upstream list works the same from inside the chroot.
rm -f "$ROOT/etc/resolv.conf"
cp -L /run/systemd/resolve/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null || cp -L /etc/resolv.conf "$ROOT/etc/resolv.conf"

printf 'Server = %s\n' "$OMARTIX_MIRROR" >"$ROOT/etc/pacman.d/mirrorlist"
echo "distro repos: $OMARTIX_MIRROR"
inroot pacman-key --init >/dev/null
inroot pacman-key --populate >/dev/null 2>&1 || true
# -Syuu: the image can be newer than the snapshot; step its packages down to
# it so nothing links against a library the boxes do not have yet.
retry inroot pacman -Syuu --noconfirm --needed base-devel git sudo
inroot id -u builder >/dev/null 2>&1 || inroot useradd -m builder
echo 'builder ALL=(ALL) NOPASSWD: /usr/bin/pacman' >"$ROOT/etc/sudoers.d/builder"
chmod 440 "$ROOT/etc/sudoers.d/builder"
# The omarchy and omarchy-artix recipes fetch the patch series from
# clutchboi556/omarchy-artix, which is private. OMARCHY_ARTIX_TOKEN is a
# read-only token for that one repo. insteadOf adds it only to that URL, so no
# other fetch sees it, and the clone's stored remote stays the plain URL.
# Without the token those two recipes fail to fetch and are reported failed;
# everything else still builds.
# Whitespace is stripped: a token pasted with a trailing newline would break
# the config line.
artix_token=${OMARCHY_ARTIX_TOKEN:-}
artix_token=${artix_token//[[:space:]]/}
if [[ -n $artix_token ]]; then
  echo "omarchy-artix token: present (${#artix_token} chars)"
  umask_was=$(umask); umask 077
  # Keep makepkg's own default config by including it.
  printf '[include]\n\tpath = /etc/makepkg.d/gitconfig\n[url "https://x-access-token:%s@github.com/clutchboi556/omarchy-artix.git"]\n\tinsteadOf = https://github.com/clutchboi556/omarchy-artix.git\n' \
    "$artix_token" >"$ROOT/home/builder/makepkg-gitconfig"
  umask "$umask_was"
  inroot chown builder:builder /home/builder/makepkg-gitconfig
  # Fail here, in one readable line, rather than as two recipes that "could
  # not read Username" much later.
  # Checked the way makepkg will read it: no global config, ours as the system one.
  if asbuilder 'GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=$MAKEPKG_GIT_CONFIG git ls-remote https://github.com/clutchboi556/omarchy-artix.git HEAD >/dev/null'; then
    echo "omarchy-artix token: can read clutchboi556/omarchy-artix"
    # Its expiry, from GitHub's response header (never the token itself), as
    # a notice: the omartix dashboard reads it and warns before it runs out.
    # The token goes to curl on stdin, not on its command line.
    artix_exp=$(printf 'Authorization: Bearer %s\n' "$artix_token" |
      curl -fsS --max-time 30 -o /dev/null -D - -H @- https://api.github.com/rate_limit 2>/dev/null |
      tr -d '\r' | sed -n 's/^github-authentication-token-expiration: //Ip' || true)
    if [[ -n $artix_exp ]]; then echo "::notice::OMARCHY_ARTIX_TOKEN expires $artix_exp"
    else echo "omarchy-artix token: GitHub reported no expiry"; fi
  else
    echo "::error::OMARCHY_ARTIX_TOKEN cannot read clutchboi556/omarchy-artix (expired, or missing Contents: Read-only on that repo?)"
  fi
else
  echo "::warning::OMARCHY_ARTIX_TOKEN is not set; omarchy and omarchy-artix will fail to fetch"
fi
unset artix_token
sed -i "s/^#\?MAKEFLAGS=.*/MAKEFLAGS=\"-j$(nproc)\"/" "$ROOT/etc/makepkg.conf"
echo "::endgroup::"

# ── 2. what is published now ───────────────────────────────────────────────
declare -A PUBVER=() PUBFILE=()
db=$OUT/current/$REPO.db.tar.gz
if [[ -s $db ]]; then
  t=$(mktemp -d); tar -xf "$db" -C "$t"
  for desc in "$t"/*/desc; do
    n=$(sed -n '/^%NAME%$/{n;p}' "$desc")
    PUBVER[$n]=$(sed -n '/^%VERSION%$/{n;p}' "$desc")
    PUBFILE[$n]=$(sed -n '/^%FILENAME%$/{n;p}' "$desc")
  done
  rm -rf "$t"
fi

# ── 3. recipes ─────────────────────────────────────────────────────────────
echo "::group::recipes"
rm -rf "$ROOT/home/builder/build" /tmp/omarchy-pkgs
mkdir -p "$ROOT/home/builder/build"
# A clone that died halfway leaves a directory the next try can't clone into.
fresh_clone() { rm -rf "${@: -1}"; git clone "$@"; }
retry fresh_clone -q --depth 1 --branch master "$OMARCHY_PKGS" /tmp/omarchy-pkgs
echo "omarchy-pkgs at $(git -C /tmp/omarchy-pkgs rev-parse --short HEAD)"
wanted=()
declare -A NOCHECK=() AHEAD=() MIRROR=() ELOGIND=()
while read -r src name arches opts; do
  [[ -z $src || $src == \#* ]] && continue
  # third column: the arches to build it for, comma-separated; default aarch64
  [[ ,${arches:-aarch64}, == *,$ARCH,* ]] || continue
  # fourth column: nocheck builds without the recipe's test step, and so
  # without its checkdepends
  [[ ,${opts:-}, == *,nocheck,* ]] && NOCHECK[$name]=1
  # elogind: sd-bus/sd-login from libelogind instead of libsystemd (below)
  [[ ,${opts:-}, == *,elogind,* ]] && ELOGIND[$name]=1
  # ahead=GROUP: carried only while the group is ahead of the distro (step 4)
  [[ ,${opts:-}, =~ ,ahead=([^,]+), ]] && AHEAD[$name]=${BASH_REMATCH[1]}
  # ref=COMMIT (arch only): that packaging commit instead of the latest
  ref=""; [[ ,${opts:-}, =~ ,ref=([0-9a-f]+), ]] && ref=${BASH_REMATCH[1]}
  dst=$ROOT/home/builder/build/$name
  case $src in
    mirror)  MIRROR[$name]=1 ;;
    omarchy) cp -a "/tmp/omarchy-pkgs/pkgbuilds/$name" "$dst" ;;
    local)   cp -a "$HERE/pkgbuilds/$name" "$dst" ;;
    # Arch's own recipe, which declares only x86_64: add this arch, exactly as
    # Arch Linux ARM does. Only for recipes reviewed as portable (packages.txt).
    arch)
      if [[ -n $ref ]]; then
        retry fresh_clone -q "$ARCH_PKGS/$name.git" "$dst" && git -C "$dst" checkout -q "$ref"
      else
        retry fresh_clone -q --depth 1 "$ARCH_PKGS/$name.git" "$dst"
      fi
      echo "$name: archlinux/packaging at $(git -C "$dst" rev-parse --short HEAD)"
      rm -rf "$dst/.git"
      grep -Eq "^arch=\(.*(any|$ARCH)" "$dst/PKGBUILD" \
        || sed -i -E "s/^arch=\((.*)\)/arch=(\1 '$ARCH')/" "$dst/PKGBUILD"
      # Artix ships libudev.so in libudev, not systemd-libs. Quoted names too
      # (signal-desktop's 'systemd-libs'): unreplaced, pacman resolves
      # systemd-libs to artix-archlinux-support, which turns on Arch's repos.
      sed -i -E "s/(^|[ ('\"])systemd-libs([ )'\"]|\$)/\1libudev\2/g" "$dst/PKGBUILD" ;;
    *) echo "unknown source '$src' for $name" >&2; echo "$name" >>"$OUT/failed"; continue ;;
  esac
  # elogind (omarchy and local recipes): libelogind carries sd-bus and
  # sd-login under the same <systemd/...> headers, so only the names change.
  # systemd-libs in the recipe becomes libelogind (on a box it would pull in
  # artix-archlinux-support, as above), and a libsystemd.pc that only requires
  # libelogind goes on this recipe's PKG_CONFIG_PATH -- never into the root,
  # where another recipe's optional libsystemd probe would find it.
  # pkgrel gets a .1: our build differs from omarchy's at the same version,
  # and must sort above it so a box holding omarchy's (x86_64 mirror until
  # 2026-11-29, links libsystemd.so.0) upgrades to ours.
  if [[ -n ${ELOGIND[$name]:-} ]]; then
    sed -i -E "s/(^|[ ('\"])systemd-libs([ )'\"]|\$)/\1libelogind\2/g" "$dst/PKGBUILD"
    sed -i -E 's/^pkgrel=([0-9]+(\.[0-9]+)?)[[:space:]]*$/pkgrel=\1.1/' "$dst/PKGBUILD"
    grep -Eq '^pkgrel=[0-9.]+\.1$' "$dst/PKGBUILD" || { echo "::error::$name: elogind could not suffix pkgrel" >&2; echo "$name" >>"$OUT/failed"; continue; }
    mkdir -p "$dst/elogind-pc"
    printf 'Name: libsystemd\nDescription: elogind standing in for libsystemd\nVersion: 257\nRequires: libelogind\n' \
      >"$dst/elogind-pc/libsystemd.pc"
  fi
  wanted+=("$name")
done <"$HERE/packages.txt"
inroot chown -R builder:builder /home/builder/build
echo "::endgroup::"

# omarchy's database, for the mirror entries: NAME -> its desc file.
declare -A MIRRORDESC=() MIRRORFILE=()
if (( ${#MIRROR[@]} )); then
  echo "::group::omarchy repo ($OMARCHY_REPO)"
  odb=$(mktemp -d)
  retry curl -fsSL --max-time 120 -o "$odb/omarchy.db" "$OMARCHY_REPO/omarchy.db"
  tar -xf "$odb/omarchy.db" -C "$odb"
  for desc in "$odb"/*/desc; do
    MIRRORDESC[$(sed -n '/^%NAME%$/{n;p}' "$desc")]=$desc
  done
  echo "${#MIRRORDESC[@]} packages"
  # Only omarchy's key, pinned by fingerprint: a key file swapped in this
  # repo must not quietly start vouching for something else.
  VERIFY_KEYRING=$odb/omarchy.gpg
  gpg --dearmor <"$HERE/keys/omarchy.asc" >"$VERIFY_KEYRING"
  got=$(gpg --show-keys --with-colons "$HERE/keys/omarchy.asc" | awk -F: '/^fpr/{print $10; exit}')
  [[ $got == "$OMARCHY_FPR" ]] || { echo "keys/omarchy.asc is $got, not omarchy's $OMARCHY_FPR" >&2; exit 1; }
  mkdir -p "$ROOT/mirror"; rm -f "$ROOT/mirror"/*
  echo "::endgroup::"
fi
dfield() { sed -n "/^%$2%\$/{n;p}" "$1"; }

# Fetch one mirror entry into $ROOT/mirror: the file the db names, its sha256
# from the db, and omarchy's signature over it.
fetch_mirror() {
  local name=$1 desc=$2 file sha out
  file=$(dfield "$desc" FILENAME); sha=$(dfield "$desc" SHA256SUM)
  retry curl -fsSL --max-time 900 -o "$ROOT/mirror/$file" "$OMARCHY_REPO/$file" || return 1
  retry curl -fsSL --max-time 60 -o "$ROOT/mirror/$file.sig" "$OMARCHY_REPO/$file.sig" || return 1
  echo "$sha  $ROOT/mirror/$file" | sha256sum -c --quiet - || { echo "$name: sha256 does not match omarchy's db" >&2; return 1; }
  out=$(gpgv --keyring "$VERIFY_KEYRING" "$ROOT/mirror/$file.sig" "$ROOT/mirror/$file" 2>&1) \
    || { echo "$out" >&2; echo "$name: not signed by omarchy's key" >&2; return 1; }
  rm -f "$ROOT/mirror/$file.sig"
  MIRRORFILE[$name]=/mirror/$file
}

# Dependencies that are themselves ours (pinta needs dotnet-core-bin's split
# packages) must be installable by `makepkg -s`, which only resolves from sync
# repos. Two repos inside the build root, never on a box: [localbuild] holds
# what this run built (so order in packages.txt is build order), and the
# published release holds everything built before. Both go BEFORE the distro's
# repos, as on the boxes: pacman takes a package from the first repo that has
# it, and an ahead package (hyprland) must build against our hyprutils, not
# the distro's older one.
mkdir -p "$ROOT/localrepo"
tar -czf "$ROOT/localrepo/localbuild.db.tar.gz" -T /dev/null
ln -sf localbuild.db.tar.gz "$ROOT/localrepo/localbuild.db"
if ! grep -q '^\[localbuild\]' "$ROOT/etc/pacman.conf"; then
  ours=$(printf '[localbuild]\nSigLevel = Never\nServer = file:///localrepo\n\n'
    if [[ -s $OUT/current/$REPO.db.tar.gz ]]; then printf '[%s]\nSigLevel = Never\nServer = %s\n\n' "$REPO" "$PUBLISHED"; fi)
  awk -v ours="$ours" '!done && /^\[/ && !/^\[options\]/ { print ours; print ""; done=1 } { print }' \
    "$ROOT/etc/pacman.conf" >"$ROOT/etc/pacman.conf.new"
  mv "$ROOT/etc/pacman.conf.new" "$ROOT/etc/pacman.conf"
fi
retry inroot pacman -Sy --noconfirm >/dev/null

# ahead groups: a group is carried while ANY member's pkgver (pkgrels from two
# distros don't compare) is newer than the distro's, and then every member is
# carried, so hyprland is never mixed with a distro hyprutils it wasn't built
# against. Once the whole group has caught up it is skipped, and leaving it out
# of wanted_pkgs drops our copies from the index, so boxes go back to the
# distro's builds.
declare -A RECIPEVER=() DISTROVER=() GROUP_ON=()
for name in "${!AHEAD[@]}"; do
  srcinfo=$(asbuilder "cd ~/build/$name && makepkg --printsrcinfo")
  first=$(sed -n 's/^pkgname = //p' <<<"$srcinfo" | head -1)
  v=$(sed -n 's/^\tpkgver = //p' <<<"$srcinfo" | head -1); ep=$(sed -n 's/^\tepoch = //p' <<<"$srcinfo" | head -1)
  RECIPEVER[$name]=${ep:+$ep:}$v
  DISTROVER[$name]=$(inroot pacman -Sl | awk -v n="$first" -v r="$REPO" \
    '$2 == n && $1 != "localbuild" && $1 != r { v = $3; sub(/-[^-]*$/, "", v); print v; exit }')
  if [[ -z ${DISTROVER[$name]} ]] || (( $(inroot vercmp "${DISTROVER[$name]}" "${RECIPEVER[$name]}") < 0 )); then
    GROUP_ON[${AHEAD[$name]}]=1
  fi
  echo "ahead group ${AHEAD[$name]}: $name ${RECIPEVER[$name]}, distro ${DISTROVER[$name]:-(none)}"
done

# Published builds the distro moved out from under. A rebuild is keyed on the
# version, so a published package whose library the snapshot has since moved
# (hyprland 0.57.2-3 vs libhyprgraphics.so=6 -> 7 when mirror.omartix.org
# advanced, 2026-12-08) would sit uninstallable on every box until its next
# version bump. Resolve each published package from an EMPTY local db (only
# the build root's sync dbs: the snapshot plus what we published), and rebuild
# the recipe of any package with a dependency nothing provides. A package that
# fails only because one of OURS fails (omasnap needs hyprland) is not
# flagged: the culprit gets its own rebuild. pacman prints the "unable to
# satisfy" lines on stdout, so capture both streams.
declare -A UNRESOLVED=() OURS=()
if inroot pacman -Sl "$REPO" >/dev/null 2>&1; then
  inroot bash -c 'rm -rf /tmp/rcheck && mkdir -p /tmp/rcheck/local && ln -s /var/lib/pacman/sync /tmp/rcheck/sync'
  mapfile -t ourpkgs < <(inroot pacman -Slq "$REPO")
  for p in "${ourpkgs[@]}"; do OURS[$p]=1; done
  for p in "${ourpkgs[@]}"; do
    out=$(inroot pacman --dbpath /tmp/rcheck -Sp --print-format x "$REPO/$p" 2>&1) && continue
    while IFS= read -r line; do
      [[ $line =~ unable\ to\ satisfy\ dependency\ \'([^\']+)\'\ required\ by\ (.+)$ ]] || continue
      dep=${BASH_REMATCH[1]} by=${BASH_REMATCH[2]}
      [[ -n ${OURS[${dep%%[<>=]*}]:-} || -z ${OURS[$by]:-} ]] && continue
      [[ " ${UNRESOLVED[$by]:-} " == *" $dep "* ]] || UNRESOLVED[$by]+="${UNRESOLVED[$by]:+ }$dep"
    done <<<"$out"
  done
  for p in "${!UNRESOLVED[@]}"; do
    echo "::warning::published $p no longer resolves against the distro (${UNRESOLVED[$p]}): rebuilding"
  done
  inroot rm -rf /tmp/rcheck
fi
# unresolvable NAMES...: true if any of these published packages is flagged
unresolved() { local p; for p; do [[ -n ${UNRESOLVED[$p]:-} ]] && return 0; done; return 1; }

# ── 4. build what is new ───────────────────────────────────────────────────
forced() { local r=${REBUILD:-}; [[ ${FORCE:-false} == true || " ${r//,/ } " == *" $1 "* ]]; }
[[ -n ${REBUILD:-} ]] && echo "rebuilding even if published: $REBUILD"
built=()
wanted_pkgs=()   # every package name the recipes produce (split packages too)
declare -A RECIPEPKGS=()
deferred=()
for name in "${wanted[@]}"; do
  if [[ -n ${MIRROR[$name]:-} ]]; then
    desc=${MIRRORDESC[$name]:-}
    if [[ -z $desc ]]; then
      echo "::error::$name is not in omarchy's $ARCH repo"
      echo "$name" >>"$OUT/failed"
      # keep what is published: a package omarchy drops for a day must not
      # vanish from the boxes' repo
      [[ -n ${PUBVER[$name]:-} ]] && wanted_pkgs+=("$name")
      continue
    fi
    ver=$(dfield "$desc" VERSION)
    wanted_pkgs+=("$name")
    RECIPEPKGS[$name]=$name
    if ! forced "$name" && [[ ${PUBVER[$name]:-} == "$ver" ]]; then
      # omarchy's binary: ours to re-fetch, not to rebuild against the snapshot
      unresolved "$name" && echo "::warning::$name (omarchy's build) does not resolve against the distro: ${UNRESOLVED[$name]}"
      echo "$name $ver: already published"
      continue
    fi
    echo "::group::$name ${PUBVER[$name]:-(new)} -> $ver (omarchy's build)"
    if fetch_mirror "$name" "$desc"; then
      built+=("$name")
    else
      echo "::error::$name could not be mirrored"
      echo "$name" >>"$OUT/failed"
    fi
    echo "::endgroup::"
    continue
  fi
  srcinfo=$(asbuilder "cd ~/build/$name && makepkg --printsrcinfo")
  field() { sed -n "s/^\t$1 = //p" <<<"$srcinfo" | head -1; }
  mapfile -t pkgs < <(sed -n 's/^pkgname = //p' <<<"$srcinfo")
  # A split recipe (dotnet-core-bin) publishes under its package names, never
  # its base name, so compare against the first of them.
  ver=$(field pkgver)-$(field pkgrel); ep=$(field epoch); [[ -n $ep ]] && ver=$ep:$ver
  # ahead group caught up (see above): not carried. A member whose distro
  # build is strictly newer than Arch's recipe is never carried either, or our
  # repo, listed first on the boxes, would hide the newer one.
  if [[ -n ${AHEAD[$name]:-} ]]; then
    g=${AHEAD[$name]} d=${DISTROVER[$name]}
    if [[ -z ${GROUP_ON[$g]:-} ]] || { [[ -n $d ]] && (( $(inroot vercmp "$d" "${RECIPEVER[$name]}") > 0 )); }; then
      echo "$name $ver: distro has ${d:-(none)}, not carried${PUBVER[${pkgs[0]}]:+ (dropping ours from the index)}"
      continue
    fi
  fi
  wanted_pkgs+=("${pkgs[@]}")
  RECIPEPKGS[$name]="${pkgs[*]}"
  # Our rebuilds of a published version carry pkgrel REL.0.N: pacman never
  # replaces an installed build with another of the same version (the
  # workstation kept its .so=6 hyprland 0.57.2-3 over the .so=7 rebuild,
  # 2026-12-08), and REL.0.N sorts above REL but below Arch's next REL.1 or
  # REL+1, so a real upstream release still wins.
  pub=${PUBVER[${pkgs[0]}]:-} same="" n=0
  if [[ $pub == "$ver" ]]; then same=1
  elif [[ $pub =~ ^"$ver"\.0\.([0-9]+)$ ]]; then same=1 n=${BASH_REMATCH[1]}
  fi
  if [[ -n $same ]] && ! forced "$name" && ! unresolved "${pkgs[@]}"; then
    echo "$name $pub: already published"
    continue
  fi
  if [[ -n $same ]]; then
    rel=$(field pkgrel).0.$((n + 1))
    asbuilder "sed -i -E 's/^pkgrel=.*/pkgrel=$rel/' ~/build/$name/PKGBUILD"
    if ! grep -qx "pkgrel=$rel" "$ROOT/home/builder/build/$name/PKGBUILD"; then
      echo "::error::$name: could not set pkgrel=$rel for the rebuild" >&2; echo "$name" >>"$OUT/failed"; continue
    fi
    ver=${ver%-*}-$rel
    echo "$name: published $pub, rebuilding as $ver so boxes that have it upgrade"
  fi
  if (( SECONDS > BUILD_BUDGET_MIN * 60 )); then
    echo "$name $ver: past the ${BUILD_BUDGET_MIN}-minute budget, left for the next run"
    deferred+=("$name")
    continue
  fi
  echo "::group::$name ${PUBVER[${pkgs[0]}]:-(new)} -> $ver"
  if asbuilder "cd ~/build/$name && ${ELOGIND[$name]:+PKG_CONFIG_PATH=/home/builder/build/$name/elogind-pc }makepkg -s --noconfirm --cleanbuild --needed${NOCHECK[$name]:+ --nocheck}"; then
    built+=("$name")
    mapfile -t made < <(asbuilder "cd ~/build/$name && makepkg --packagelist")
    for f in "${made[@]}"; do [[ -f $ROOT$f ]] && cp "$ROOT$f" "$ROOT/localrepo/"; done
    inroot bash -c 'cd /localrepo && repo-add -q localbuild.db.tar.gz *.pkg.tar.*' >/dev/null
    retry inroot pacman -Sy --noconfirm >/dev/null
  else
    echo "::error::$name failed to build"
    echo "$name" >>"$OUT/failed"
  fi
  echo "::endgroup::"
done

# An ahead group is all or nothing: if any member failed, none of it is
# published and our earlier copies leave the index, so boxes fall back to the
# distro's matching set. (2026-11-02: aquamarine 0.16 went out without the
# hyprland/hyprtoolkit built against it, and pacman -Syu refused the update.)
declare -A GROUP_FAILED=()
while read -r f; do [[ -n ${AHEAD[$f]:-} ]] && GROUP_FAILED[${AHEAD[$f]}]=1; done <"$OUT/failed"
for g in "${!GROUP_FAILED[@]}"; do
  drop=()
  for name in "${!AHEAD[@]}"; do [[ ${AHEAD[$name]} == "$g" ]] && drop+=("$name"); done
  echo "::error::ahead group $g incomplete; not publishing: ${drop[*]}"
  for name in "${drop[@]}"; do
    built=($(printf '%s\n' "${built[@]}" | grep -vx "$name" || true))
    for pk in ${RECIPEPKGS[$name]:-}; do
      wanted_pkgs=($(printf '%s\n' "${wanted_pkgs[@]}" | grep -vx "$pk" || true))
    done
  done
done

# ── 5. sign, index, stage ──────────────────────────────────────────────────
mkdir -p "$ROOT/repo"; rm -f "$ROOT/repo"/*
[[ -s $db ]] && cp "$OUT/current/$REPO".{db,files}.tar.gz "$ROOT/repo/" 2>/dev/null || true
export GNUPGHOME=$(mktemp -d)
if [[ -n ${PKG_SIGNING_KEY:-} ]]; then
  gpg --batch --quiet --import <<<"$PKG_SIGNING_KEY"
  signer=$(gpg --batch --with-colons --list-secret-keys | awk -F: '/^fpr/{print $10; exit}')
fi
new=()
for name in "${built[@]}"; do
  # Ask makepkg where it put them: Armtix's makepkg.conf does not use the
  # PKGEXT/PKGDEST an Arch-shaped glob assumes (it found nothing).
  if [[ -n ${MIRROR[$name]:-} ]]; then
    files=("${MIRRORFILE[$name]}")
  else
    mapfile -t files < <(asbuilder "cd ~/build/$name && makepkg --packagelist")
  fi
  for f in "${files[@]}"; do
    f=$ROOT$f
    [[ -f $f ]] || continue
    [[ $f == *-debug-* ]] && continue
    # GitHub rewrites ':' in asset names, so an epoch'd package (asdcontrol is
    # 1:0.6.0) would be listed under a name that 404s. The name is only a
    # locator -- pacman and repo-add read the version from .PKGINFO -- so
    # publish it with '_' and let repo-add record that name.
    b=$(basename "$f"); b=${b//:/_}
    cp "$f" "$ROOT/repo/$b"
    [[ -z ${signer:-} ]] || gpg --batch --yes --detach-sign --local-user "$signer" --output "$ROOT/repo/$b.sig" "$ROOT/repo/$b"
    new+=("/repo/$b")
    old=${PUBFILE[$(tar -xOf "$f" .PKGINFO | sed -n 's/^pkgname = //p')]:-}
    if [[ -n $old && $old != "$b" ]]; then printf '%s\n%s.sig\n' "$old" "$old" >>"$OUT/stale"; fi
  done
done

# Anything published but no longer listed in packages.txt leaves the index.
gone=()
for n in "${!PUBVER[@]}"; do
  printf '%s\n' "${wanted_pkgs[@]}" | grep -qx "$n" && continue
  gone+=("$n"); printf '%s\n%s.sig\n' "${PUBFILE[$n]}" "${PUBFILE[$n]}" >>"$OUT/stale"
done

if (( ${#new[@]} || ${#gone[@]} )); then
  (( ${#new[@]} )) && inroot repo-add --quiet "/repo/$REPO.db.tar.gz" "${new[@]}"
  (( ${#gone[@]} )) && inroot repo-remove --quiet "/repo/$REPO.db.tar.gz" "${gone[@]}"
  # Release assets cannot be symlinks; publish the names pacman asks for as copies.
  for k in db files; do cp -L "$ROOT/repo/$REPO.$k.tar.gz" "$ROOT/repo/$REPO.$k.tmp"; rm -f "$ROOT/repo/$REPO.$k"; mv "$ROOT/repo/$REPO.$k.tmp" "$ROOT/repo/$REPO.$k"; done
  # Sign the database too, so boxes can use SigLevel = Required: a tampered
  # index can then not even point at a different signed package, and
  # omarchy-artix-syu treats the repo as signed instead of cross-checking
  # mirrors it doesn't have.
  if [[ -n ${signer:-} ]]; then
    for k in db files; do
      for f in "$ROOT/repo/$REPO.$k" "$ROOT/repo/$REPO.$k.tar.gz"; do
        gpg --batch --yes --detach-sign --local-user "$signer" --output "$f.sig" "$f"
      done
    done
  fi
  find "$ROOT/repo" -maxdepth 1 -type f ! -name "*.old" -exec cp -t "$OUT/publish/" {} +
fi
rm -rf "$GNUPGHOME"

echo "built: ${built[*]:-none}"
(( ${#deferred[@]} )) && echo "::warning::left for the next run (time budget): ${deferred[*]}"
echo "removed: ${gone[*]:-none}"
echo "failed: $(tr '\n' ' ' <"$OUT/failed")"
