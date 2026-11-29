# ci/retry.sh -- sourced by the CI scripts: retry a network step that GitHub's
# API, a mirror or Tailscale dropped once (a 502 on a release upload, a reset
# mid-download). Never wrap a build or anything that isn't safe to run twice.
#
#   retry [-n TRIES] [-d DELAY] command args...
#
# TRIES defaults to 4; the waits grow DELAY, 2*DELAY, ... (default 10 s), so
# four tries wait a minute in all. Returns the last exit status when every try
# failed.
retry() {
  local tries=4 delay=10 i=1 rc
  while (( $# )); do
    case $1 in
      -n) tries=$2; shift 2 ;;
      -d) delay=$2; shift 2 ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  while true; do
    "$@" && return 0
    rc=$?
    if (( i >= tries )); then
      echo "retry: gave up after $tries tries (exit $rc): $*" >&2
      return "$rc"
    fi
    echo "retry: try $i of $tries failed (exit $rc), again in $((delay * i))s: $*" >&2
    sleep $((delay * i))
    i=$((i + 1))
  done
}
