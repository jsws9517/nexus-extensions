#!/usr/bin/env bash
# Start the local-vision HTTP service (modern runtime).
#
#   ./scripts/start.sh -home /opt/local-vision -model-dir /opt/local-vision/models/Florence-2-base -port 9090
#   LOCAL_VISION_MODEL_DIR=/opt/local-vision/models/Florence-2-base ./scripts/start.sh
#
# The modern service must be started by the user or a supervisor; clients
# (nexus-coder) only attach to a healthy /health endpoint and never spawn it.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./scripts/start.sh [options]

Options:
  -host, --host <addr>              bind address (default: 127.0.0.1)
  -port, --port <port>              port (default: 9090)
  -python, --python <path>          Python interpreter (default: LOCAL_VISION_PYTHON or <home>/.venv/bin/python)
  -home, --home <dir>               deployment root (default: LOCAL_VISION_HOME or ~/.nexus/local-vision)
  -runtime, --runtime <name>        only 'modern' is supported here (default: modern)
  -model-dir, --model-dir <dir>     model snapshot directory (required, or LOCAL_VISION_MODEL_DIR)

Example:
  ./scripts/start.sh -home /opt/local-vision -model-dir /opt/local-vision/models/Florence-2-base -port 9090
EOF
}

fail() { echo "[start] $*" >&2; exit 1; }

BIND_HOST='127.0.0.1' PORT=9090 PYTHON='' HOME_DIR='' RUNTIME='' MODEL_DIR=''

while [[ $# -gt 0 ]]; do
  case "$1" in
    -host|--host)
      [[ $# -ge 2 ]] || fail "missing value for $1"; BIND_HOST="$2"; shift 2 ;;
    -port|--port)
      [[ $# -ge 2 ]] || fail "missing value for $1"; PORT="$2"; shift 2 ;;
    -python|--python)
      [[ $# -ge 2 ]] || fail "missing value for $1"; PYTHON="$2"; shift 2 ;;
    -home|--home)
      [[ $# -ge 2 ]] || fail "missing value for $1"; HOME_DIR="$2"; shift 2 ;;
    -runtime|--runtime)
      [[ $# -ge 2 ]] || fail "missing value for $1"; RUNTIME="$2"; shift 2 ;;
    -model-dir|--model-dir)
      [[ $# -ge 2 ]] || fail "missing value for $1"; MODEL_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown argument: $1 (see --help)" ;;
  esac
done

# The launcher's own location is not a deployment root. Use an explicit -home,
# persisted configuration, the old variables (migration), or the default.
home_from_server() {
  [[ -n "$1" ]] || return 1
  [[ "$(basename "$1")" == "local_vision_server.py" ]] || return 1
  local dir
  dir="$(cd "$(dirname "$1")/.." && pwd)" || return 1
  printf '%s\n' "$dir"
}

home_from_python() {
  [[ -n "$1" ]] || return 1
  case "$1" in
    */.venv/*) printf '%s\n' "${1%%/.venv/*}" ;;
  esac
}

if [[ -z "$HOME_DIR" ]]; then HOME_DIR="${LOCAL_VISION_HOME:-}"; fi
if [[ -z "$HOME_DIR" ]]; then HOME_DIR="$(home_from_server "${LLMA_VISION_SERVER:-}" || true)"; fi
if [[ -z "$HOME_DIR" ]]; then HOME_DIR="$(home_from_python "${LLMA_VISION_PYTHON:-}" || true)"; fi
if [[ -z "$HOME_DIR" ]]; then HOME_DIR="$HOME/.nexus/local-vision"; fi
HOME_DIR="$(realpath -m "$HOME_DIR")"

if [[ -z "$RUNTIME" ]]; then RUNTIME='modern'; fi
if [[ "$RUNTIME" != "modern" ]]; then
  fail "Legacy runtime uses the stdio helper and does not bind a port. nexus-coder spawns it automatically. For a manual debug session run: '$HOME_DIR/.venv/bin/python' '$HOME_DIR/src/local_vision_stdio.py' --runtime legacy"
fi

if [[ -z "$PYTHON" ]]; then PYTHON="${LOCAL_VISION_PYTHON:-}"; fi
if [[ -z "$PYTHON" ]]; then PYTHON="${LLMA_VISION_PYTHON:-}"; fi
if [[ -z "$PYTHON" ]]; then PYTHON="$HOME_DIR/.venv/bin/python"; fi
if [[ ! -e "$PYTHON" ]]; then
  fail "Python interpreter not found: $PYTHON. Run ./scripts/install-nexus.sh -runtime modern, or pass -python <path>."
fi

SERVER="${LOCAL_VISION_SERVER:-}"
if [[ -z "$SERVER" ]]; then SERVER="$HOME_DIR/src/local_vision_server.py"; fi
if [[ ! -f "$SERVER" ]]; then
  fail "Server entry not found: $SERVER. Run ./scripts/install-nexus.sh -runtime modern, or pass -home <deployment>."
fi

if [[ -z "$MODEL_DIR" ]]; then MODEL_DIR="${LOCAL_VISION_MODEL_DIR:-}"; fi
if [[ -z "$MODEL_DIR" ]]; then
  fail "Modern runtime requires -model-dir or LOCAL_VISION_MODEL_DIR. Example: ./scripts/start.sh -model-dir /opt/local-vision/models/Florence-2-base"
fi

exec "$PYTHON" "$SERVER" --host "$BIND_HOST" --port "$PORT" --runtime modern --model-dir "$MODEL_DIR"
