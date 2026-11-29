#!/bin/bash
# ci/publish.sh -- push what ci/build.sh staged to the rolling release named for
# the channel and arch (omartix-testing-<arch>), which IS the pacman repo:
#   Server = https://github.com/<repo>/releases/download/omartix-testing-$arch
#
# New files first, stale ones after, so the db never points at a missing file.
set -euo pipefail
# shellcheck source=ci/retry.sh
source "$(dirname "$0")/retry.sh"
OUT=${OUT:-out}
TAG=${TAG:-omartix-testing-${ARCH:-$(uname -m)}}

shopt -s nullglob
# Packages before the database, in two separate uploads: one upload of both
# let the new db go live while a package it lists was still uploading, and a
# box updating in that second got a 404 for it (workstation, 2026-11-29).
# --clobber makes a retry after a half-finished upload safe.
pkgs=() dbs=()
for f in "$OUT"/publish/*; do
  case ${f##*/} in
    *.pkg.tar.*) pkgs+=("$f") ;;
    *) dbs+=("$f") ;;
  esac
done
(( ${#pkgs[@]} )) && retry gh release upload "$TAG" "${pkgs[@]}" --clobber
(( ${#dbs[@]} )) && retry gh release upload "$TAG" "${dbs[@]}" --clobber
sort -u "$OUT/stale" | while read -r a; do
  [[ -n $a ]] || continue
  retry -n 3 gh release delete-asset "$TAG" "$a" --yes 2>/dev/null && echo "removed $a" || true
done

# Heal the db's twin names. Each of <repo>.db/.files is published twice, as
# itself and as .tar.gz, with identical content and .sig. An upload that dies
# after --clobber deleted the old copy (a GitHub 502, 2026-11-29) leaves one
# name missing, and a run with nothing to build never republishes it -- pacman
# doesn't mind, but promote.sh copies every name and fails. Restore a missing
# name from its twin.
REPO=${TAG%-*}
assets=$(retry gh release view "$TAG" --json assets -q '.assets[].name')
heal=$(mktemp -d)
for k in db files; do
  for s in "" .sig; do
    a=$REPO.$k$s b=$REPO.$k.tar.gz$s
    have_a=$(grep -cxF -- "$a" <<<"$assets" || true)
    have_b=$(grep -cxF -- "$b" <<<"$assets" || true)
    if (( have_a && !have_b )); then src=$a dst=$b
    elif (( have_b && !have_a )); then src=$b dst=$a
    else continue
    fi
    retry gh release download "$TAG" --clobber -D "$heal" -p "$src"
    mv "$heal/$src" "$heal/$dst"
    retry gh release upload "$TAG" "$heal/$dst" --clobber
    echo "restored $dst from $src"
  done
done
rm -rf "$heal"

if [[ -s $OUT/failed ]]; then
  echo "::error::did not build: $(tr '\n' ' ' <"$OUT/failed")"
  exit 1
fi
