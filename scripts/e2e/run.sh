#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
PY="/opt/homebrew/bin/python3"
[ -x "$PY" ] || PY="python3"
export PYTHONPATH="$ROOT/scripts/e2e"
exec "$PY" -I -B "$ROOT/scripts/e2e/run_e2e.py" "$@"
