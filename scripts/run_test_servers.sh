#!/bin/zsh
# Local test servers for Packages/MediaSources integration tests.
#
#   scripts/run_test_servers.sh up      # start (and first-run-configure) all servers
#   scripts/run_test_servers.sh down    # stop and remove containers (keeps Jellyfin config volume)
#   scripts/run_test_servers.sh reset   # down + delete Jellyfin volumes (next `up` re-runs the wizard)
#   scripts/run_test_servers.sh status
#
# All servers expose Samples/ read-only. Credentials: see scripts/test-servers/README.md
set -euo pipefail

DOCKER="${DOCKER:-/usr/local/bin/docker}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SAMPLES="${SAMPLES:-$ROOT/Samples}"
HERE="$ROOT/scripts/test-servers"
P=freefuse-test

SMB_PORT=4450
JELLYFIN_PORT=8096
WEBDAV_PORT=8081
WEBDAV_DIGEST_PORT=8082
TEST_USER=ffuser
TEST_PASS=ffpass

die() { print -u2 "error: $*"; exit 1; }

ensure_docker() {
  [[ -x "$DOCKER" ]] || die "docker not found at $DOCKER (set DOCKER=…)"
  if ! "$DOCKER" info >/dev/null 2>&1; then
    if command -v orbctl >/dev/null; then
      print "starting OrbStack…"; orbctl start >/dev/null 2>&1 || true
    fi
    for _ in {1..30}; do "$DOCKER" info >/dev/null 2>&1 && return; sleep 2; done
    die "docker daemon not reachable"
  fi
}

running() { [[ "$("$DOCKER" inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]; }

start() { # name, docker run args...
  local name=$1; shift
  if running "$name"; then print "  $name already running"; return; fi
  "$DOCKER" rm -f "$name" >/dev/null 2>&1 || true
  "$DOCKER" run -d --name "$name" --label "$P=1" --restart unless-stopped "$@" >/dev/null
  print "  started $name"
}

wait_http() { # url, expect-any-status
  for _ in {1..60}; do
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" || true)
    [[ "$code" != "000" ]] && return 0
    sleep 1
  done
  die "$1 did not respond"
}

wait_tcp() { for _ in {1..60}; do nc -z 127.0.0.1 "$1" 2>/dev/null && return 0; sleep 1; done; die "port $1 not open"; }

up() {
  ensure_docker
  [[ -d "$SAMPLES" ]] || die "Samples not found at $SAMPLES (run scripts/make_samples.sh)"

  print "→ Samba (dperson/samba) on smb://$TEST_USER@127.0.0.1:$SMB_PORT/media"
  start $P-samba -p $SMB_PORT:445 -v "$SAMPLES":/media:ro \
    dperson/samba:latest -n -r \
      -u "$TEST_USER;$TEST_PASS" \
      -s "media;/media;yes;yes;no;$TEST_USER" \
      -g "server min protocol = SMB2" -g "vfs objects = catia fruit streams_xattr" \
      -g "fruit:metadata = stream" -g "ea support = yes"

  print "→ WebDAV (wsgidav) Basic on http://127.0.0.1:$WEBDAV_PORT/, Digest on :$WEBDAV_DIGEST_PORT"
  if ! "$DOCKER" image inspect $P-wsgidav >/dev/null 2>&1; then
    "$DOCKER" build -q -t $P-wsgidav "$HERE/wsgidav" >/dev/null
  fi
  start $P-webdav -p $WEBDAV_PORT:8080 -v "$SAMPLES":/media:ro -v "$HERE/wsgidav/basic.yaml":/config/wsgidav.yaml:ro $P-wsgidav
  start $P-webdav-digest -p $WEBDAV_DIGEST_PORT:8080 -v "$SAMPLES":/media:ro -v "$HERE/wsgidav/digest.yaml":/config/wsgidav.yaml:ro $P-wsgidav

  print "→ Jellyfin on http://127.0.0.1:$JELLYFIN_PORT (UDP discovery 7359)"
  start $P-jellyfin -p $JELLYFIN_PORT:8096 -p 7359:7359/udp \
    -v $P-jellyfin-config:/config -v $P-jellyfin-cache:/cache -v "$SAMPLES":/media:ro \
    jellyfin/jellyfin:latest

  wait_tcp $SMB_PORT
  wait_http "http://127.0.0.1:$WEBDAV_PORT/"
  wait_http "http://127.0.0.1:$WEBDAV_DIGEST_PORT/"
  python3 -I "$HERE/jellyfin_setup.py" "http://127.0.0.1:$JELLYFIN_PORT"
  print "\nAll up. Run integration tests with:\n  cd Packages/MediaSources && FREEFUSE_IT=1 swift test"
}

down() {
  ensure_docker
  for c in samba webdav webdav-digest jellyfin; do
    "$DOCKER" rm -f $P-$c >/dev/null 2>&1 && print "  removed $P-$c" || true
  done
}

reset() {
  down
  "$DOCKER" volume rm -f $P-jellyfin-config $P-jellyfin-cache >/dev/null 2>&1 || true
  "$DOCKER" rmi -f $P-wsgidav >/dev/null 2>&1 || true
  print "  volumes removed"
}

status() {
  ensure_docker
  "$DOCKER" ps -a --filter "label=$P=1" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  reset) reset ;;
  status) status ;;
  *) print "usage: $0 up|down|reset|status"; exit 2 ;;
esac
