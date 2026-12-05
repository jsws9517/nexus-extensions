#!/usr/bin/env bash
# Create/refresh the local-vision Python environment and prepare model weights.
#
#   ./scripts/setup.sh -runtime legacy
#   ./scripts/setup.sh -runtime modern -model-dir /opt/local-vision/models/Florence-2-base
#
# Idempotent: an existing venv with torch/transformers installed is reused,
# and an already-complete snapshot is not downloaded again.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  cat <<'EOF'
Usage: ./scripts/setup.sh [options]

Options:
  -runtime, --runtime <legacy|modern>   runtime to prepare (default: LOCAL_VISION_RUNTIME or legacy)
  -home, --home <dir>                   deployment root (default: LOCAL_VISION_HOME or ~/.nexus/local-vision)
  -model-dir, --model-dir <dir>         modern snapshot dir (default: <home>/models/Florence-2-base)
  -python, --python <path>              base interpreter used to create the venv (Python 3.10+)
  -mirror, --mirror <url>               HuggingFace endpoint mirror (sets HF_ENDPOINT)
  -pypi-mirror, --pypi-mirror <url>     PyPI mirror passed to pip (-i)
  -skip-deps, --skip-deps               do not install Python dependencies
  -skip-model, --skip-model             do not prepare model weights
  -link, --link                         link the modern snapshot to the HF cache (symlink) instead of copying
  -h, --help                            show this help

Examples:
  ./scripts/setup.sh -runtime legacy
  ./scripts/setup.sh -runtime modern -model-dir /opt/local-vision/models/Florence-2-base
EOF
}

fail() { echo "[setup] $*" >&2; exit 1; }

RUNTIME='' HOME_DIR='' MODEL_DIR='' PYTHON='' MIRROR='' PYPY_MIRROR=''
SKIP_DEPS=0 SKIP_MODEL=0 LINK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -runtime|--runtime)
      [[ $# -ge 2 ]] || fail "missing value for $1"; RUNTIME="$2"; shift 2 ;;
    -home|--home)
      [[ $# -ge 2 ]] || fail "missing value for $1"; HOME_DIR="$2"; shift 2 ;;
    -model-dir|--model-dir)
      [[ $# -ge 2 ]] || fail "missing value for $1"; MODEL_DIR="$2"; shift 2 ;;
    -python|--python)
      [[ $# -ge 2 ]] || fail "missing value for $1"; PYTHON="$2"; shift 2 ;;
    -mirror|--mirror)
      [[ $# -ge 2 ]] || fail "missing value for $1"; MIRROR="$2"; shift 2 ;;
    -pypi-mirror|--pypi-mirror)
      [[ $# -ge 2 ]] || fail "missing value for $1"; PYPY_MIRROR="$2"; shift 2 ;;
    -skip-deps|--skip-deps)    SKIP_DEPS=1; shift ;;
    -skip-model|--skip-model)  SKIP_MODEL=1; shift ;;
    -link|--link)              LINK=1; shift ;;
    -h|--help)                 usage; exit 0 ;;
    *) fail "unknown argument: $1 (see --help)" ;;
  esac
done

# Same resolution order as install-nexus.sh: an explicit -home wins, then the
# persisted root, then the old variables (one-release migration), then default.
# The script's own location is never a candidate.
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

if [[ -z "$RUNTIME" ]]; then RUNTIME="${LOCAL_VISION_RUNTIME:-legacy}"; fi
case "$RUNTIME" in
  legacy|modern) ;;
  *)
    echo "[setup] warning: unknown runtime '$RUNTIME'; falling back to legacy." >&2
    RUNTIME='legacy'
    ;;
esac

VENV="$HOME_DIR/.venv"
VENV_PYTHON="$VENV/bin/python"

if [[ ! -e "$VENV_PYTHON" ]]; then
  if [[ -z "$PYTHON" ]]; then
    if command -v python3 >/dev/null 2>&1; then
      PYTHON="$(command -v python3)"
    elif command -v python >/dev/null 2>&1; then
      PYTHON="$(command -v python)"
    fi
  fi
  [[ -n "$PYTHON" ]] || fail "No Python interpreter found. Install Python 3.10+ or pass -python <path>."
  [[ -e "$PYTHON" ]] || fail "Python interpreter not found: $PYTHON"
  echo "[setup] Creating venv: $VENV"
  "$PYTHON" -m venv "$VENV" || fail "Failed to create venv at $VENV"
fi

if [[ $SKIP_DEPS -eq 0 ]]; then
  if ! "$VENV_PYTHON" -c "import torch, transformers" 2>/dev/null; then
    REQUIREMENTS="$HOME_DIR/requirements.txt"
    [[ -f "$REQUIREMENTS" ]] || REQUIREMENTS="$SOURCE_ROOT/requirements.txt"
    [[ -f "$REQUIREMENTS" ]] || fail "requirements.txt not found under $HOME_DIR or $SOURCE_ROOT"
    echo "[setup] Installing Python dependencies from $REQUIREMENTS"
    "$VENV_PYTHON" -m pip install --upgrade pip || fail "pip upgrade failed"
    if [[ -n "$PYPY_MIRROR" ]]; then
      "$VENV_PYTHON" -m pip install -i "$PYPY_MIRROR" -r "$REQUIREMENTS" || fail "pip install failed"
    else
      "$VENV_PYTHON" -m pip install -r "$REQUIREMENTS" || fail "pip install failed"
    fi
  else
    echo "[setup] Python dependencies already installed"
  fi
fi

if [[ $SKIP_MODEL -eq 0 ]]; then
  FETCH="$HOME_DIR/scripts/fetch_model.py"
  [[ -f "$FETCH" ]] || FETCH="$SOURCE_ROOT/scripts/fetch_model.py"
  [[ -f "$FETCH" ]] || fail "fetch_model.py not found under $HOME_DIR or $SOURCE_ROOT"

  if [[ -n "$MIRROR" ]]; then
    case "$MIRROR" in
      http://*|https://*) HF_ENDPOINT="$MIRROR" ;;
      *) HF_ENDPOINT="https://$MIRROR" ;;
    esac
    export HF_ENDPOINT
  fi

  FETCH_ARGS=("$FETCH" --runtime "$RUNTIME")
  if [[ "$RUNTIME" == "modern" ]]; then
    [[ -n "$MODEL_DIR" ]] || MODEL_DIR="$HOME_DIR/models/Florence-2-base"
    FETCH_ARGS+=("--dest" "$MODEL_DIR")
    if [[ $LINK -eq 1 ]]; then FETCH_ARGS+=("--link"); fi
  fi
  "$VENV_PYTHON" "${FETCH_ARGS[@]}" || fail "Model preparation failed"
fi

echo ''
echo "[OK] local-vision environment ready"
echo "  HOME     = $HOME_DIR"
echo "  PYTHON   = $VENV_PYTHON"
echo "  RUNTIME  = $RUNTIME"
if [[ "$RUNTIME" == "modern" ]]; then
  echo "  MODELDIR = $MODEL_DIR"
else
  echo "  MODEL    = user-level HuggingFace cache"
fi
