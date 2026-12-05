#!/usr/bin/env bash
# Deploy local-vision and wire it into nexus-coder.
#
#   ./scripts/install-nexus.sh -runtime legacy
#   ./scripts/install-nexus.sh -runtime modern -model-dir /opt/local-vision/models/Florence-2-base
#   ./scripts/install-nexus.sh -runtime legacy -home /opt/local-vision -skip-setup
#   ./scripts/install-nexus.sh -uninstall
#
# legacy  : nexus-coder spawns the stdio helper; Florence-2 comes from the HF cache.
# modern  : a user/supervisor process serves HTTP; nexus-coder only attaches.
#           LOCAL_VISION_MODEL_DIR is required and is never inferred from the cache.
#
# Linux has no user-scope registry, so the persisted variables live in a
# managed env file (~/.nexus/local-vision.env) sourced from ~/.profile and
# ~/.bashrc; -uninstall removes that wiring and leaves the deployment in place.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RUNTIME_ENV='LOCAL_VISION_RUNTIME'
HOME_ENV='LOCAL_VISION_HOME'
MODEL_DIR_ENV='LOCAL_VISION_MODEL_DIR'
PYTHON_ENV='LOCAL_VISION_PYTHON'
STDIO_ENV='LOCAL_VISION_STDIO'
SERVER_ENV='LOCAL_VISION_SERVER'
IDLE_ENV='LOCAL_VISION_IDLE_MS'
LEGACY_NAMES=(LLMA_VISION_PYTHON LLMA_VISION_SERVER LLMA_VISION_IDLE_MS)
ALL_NAMES=("$RUNTIME_ENV" "$HOME_ENV" "$MODEL_DIR_ENV" "$PYTHON_ENV"
           "$STDIO_ENV" "$SERVER_ENV" "$IDLE_ENV" "${LEGACY_NAMES[@]}")

ENV_FILE="$HOME/.nexus/local-vision.env"
MARKER_BEGIN='# >>> local-vision (managed by scripts/install-nexus.sh) >>>'
MARKER_END='# <<< local-vision (managed by scripts/install-nexus.sh) <<<'

usage() {
  cat <<'EOF'
Usage: ./scripts/install-nexus.sh [options]

Options:
  -runtime, --runtime <legacy|modern>     runtime to deploy (default: LOCAL_VISION_RUNTIME or legacy)
  -home, --home <dir>                     deployment root (default: LOCAL_VISION_HOME or ~/.nexus/local-vision)
  -model-dir, --model-dir <dir>           modern snapshot dir (required for modern, or LOCAL_VISION_MODEL_DIR)
  -python, --python <path>                base interpreter used to create the venv (Python 3.10+)
  -mirror, --mirror <url>                 HuggingFace endpoint mirror
  -pypi-mirror, --pypi-mirror <url>       PyPI mirror passed to pip (-i)
  -non-interactive                        never prompt; fail with the exact command to run instead
  -remove-legacy-vars                     also delete LLMA_VISION_* (kept for one release by default)
  -no-link                                  copy model weights instead of linking to the HF cache (modern)
  -skip-setup                             do not create the venv / install deps / prepare the model
  -no-deploy                              do not copy the source tree to the deployment root
  -uninstall                              remove the persisted configuration (deployment files stay)
  -dry-run                                print the resolved values and exit without changing anything
  -h, --help                              show this help

Examples:
  ./scripts/install-nexus.sh -runtime legacy
  ./scripts/install-nexus.sh -runtime modern -model-dir /opt/local-vision/models/Florence-2-base
  ./scripts/install-nexus.sh -runtime legacy -home /opt/local-vision -skip-setup
  ./scripts/install-nexus.sh -runtime legacy -home /opt/local-vision -dry-run
  ./scripts/install-nexus.sh -uninstall
EOF
}

fail() { echo "[install] $*" >&2; exit 1; }
warn() { echo "[install] warning: $*" >&2; }

RUNTIME='' HOME_DIR='' MODEL_DIR='' PYTHON='' MIRROR='' PYPY_MIRROR=''
NON_INTERACTIVE=0 REMOVE_LEGACY_VARS=0 NO_LINK=0 UNINSTALL=0
SKIP_SETUP=0 NO_DEPLOY=0 DRY_RUN=0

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
    -non-interactive)      NON_INTERACTIVE=1; shift ;;
    -remove-legacy-vars)   REMOVE_LEGACY_VARS=1; shift ;;
    -no-link)              NO_LINK=1; shift ;;
    -uninstall)            UNINSTALL=1; shift ;;
    -skip-setup)           SKIP_SETUP=1; shift ;;
    -no-deploy)            NO_DEPLOY=1; shift ;;
    -dry-run)              DRY_RUN=1; shift ;;
    -h|--help)             usage; exit 0 ;;
    *) fail "unknown argument: $1 (see --help)" ;;
  esac
done

is_interactive() {
  [[ $NON_INTERACTIVE -eq 0 ]] && [[ -t 0 ]]
}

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

# "User scope" reads: the process environment first, then the persisted env file.
get_setting() {
  local name="$1" val
  if [[ -n "${!name:-}" ]]; then
    printf '%s\n' "${!name}"
    return 0
  fi
  if [[ -f "$ENV_FILE" ]]; then
    val="$(awk -v n="$name" '
      index($0, "export " n "=") == 1 {
        v = substr($0, length("export " n "=") + 1)
        sub(/^"/, "", v); sub(/"$/, "", v)
        print v; exit
      }' "$ENV_FILE" 2>/dev/null)" || val=''
    if [[ -n "$val" ]]; then printf '%s\n' "$val"; fi
  fi
}

test_model_dir() {
  local dir="$1" f
  [[ -d "$dir" ]] || return 1
  for f in config.json model.safetensors preprocessor_config.json \
           processing_florence2.py modeling_florence2.py \
           tokenizer.json tokenizer_config.json; do
    [[ -f "$dir/$f" ]] || return 1
  done
  return 0
}

escape_dq() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  v="${v//\$/\\\$}"
  printf '%s' "$v"
}

write_env_file() {
  local pair k v tmp
  mkdir -p "$(dirname "$ENV_FILE")"
  tmp="${ENV_FILE}.tmp"
  {
    echo '# local-vision configuration, managed by scripts/install-nexus.sh'
    for pair in "${SET_PAIRS[@]}"; do
      k="${pair%%=*}"; v="${pair#*=}"
      printf 'export %s="%s"\n' "$k" "$(escape_dq "$v")"
    done
    if [[ ${#REMOVE_NAMES[@]} -gt 0 ]]; then
      for v in "${REMOVE_NAMES[@]}"; do
        printf 'unset %s\n' "$v"
      done
    fi
  } > "$tmp"
  mv "$tmp" "$ENV_FILE"
  chmod 644 "$ENV_FILE"
}

wire_profiles() {
  local f files=()
  for f in "$HOME/.profile" "$HOME/.bashrc"; do
    if [[ -e "$f" ]]; then files+=("$f"); fi
  done
  if [[ ${#files[@]} -eq 0 ]]; then
    files=("$HOME/.profile")
    echo "[install] Neither ~/.profile nor ~/.bashrc exists; created ~/.profile"
  fi
  for f in "${files[@]}"; do
    if ! grep -qF "$MARKER_BEGIN" "$f" 2>/dev/null; then
      {
        echo ''
        echo "$MARKER_BEGIN"
        echo "[ -f \"$ENV_FILE\" ] && . \"$ENV_FILE\""
        echo "$MARKER_END"
      } >> "$f"
      echo "[install] Wired $ENV_FILE into $f"
    fi
  done
}

strip_profile_wiring() {
  local f
  for f in "$HOME/.profile" "$HOME/.bashrc"; do
    [[ -e "$f" ]] || continue
    if grep -qF "$MARKER_BEGIN" "$f" 2>/dev/null; then
      awk -v s="$MARKER_BEGIN" -v e="$MARKER_END" '
        $0 == s { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip  { print }
      ' "$f" > "${f}.lv-tmp" && mv "${f}.lv-tmp" "$f"
      echo "[install] Removed local-vision wiring from $f"
    fi
  done
}

if [[ $UNINSTALL -eq 1 ]]; then
  rm -f "$ENV_FILE"
  strip_profile_wiring
  for name in "${ALL_NAMES[@]}"; do unset "$name"; done
  echo '[OK] Removed local-vision configuration (env file + profile wiring)'
  echo '     Deployment files were left in place.'
  exit 0
fi

# ---- runtime ---------------------------------------------------------------
DETECTED_LEGACY=0
if [[ -n "$(get_setting LLMA_VISION_SERVER)" || -n "$(get_setting LLMA_VISION_PYTHON)" ]]; then
  DETECTED_LEGACY=1
fi

RUNTIME_SOURCE='command line'
if [[ -z "$RUNTIME" ]]; then
  RUNTIME="$(get_setting "$RUNTIME_ENV")"
  if [[ -n "$RUNTIME" ]]; then RUNTIME_SOURCE="$RUNTIME_ENV"; fi
fi
if [[ -z "$RUNTIME" ]]; then
  RUNTIME='legacy'
  if [[ $DETECTED_LEGACY -eq 1 ]]; then
    RUNTIME_SOURCE='default, migrated from LLMA_VISION_*'
    warn "Detected old LLMA_VISION_* wiring; migrating to legacy (stdio) runtime."
    warn "Run with -runtime modern if you want to keep the HTTP service architecture."
  else
    RUNTIME_SOURCE='default'
  fi
fi
case "$RUNTIME" in
  legacy|modern) ;;
  *)
    warn "Unknown runtime '$RUNTIME'; falling back to legacy."
    RUNTIME='legacy'
    RUNTIME_SOURCE='fallback from unknown value'
    ;;
esac

# ---- deployment root -------------------------------------------------------
HOME_SOURCE='command line'
if [[ -z "$HOME_DIR" ]]; then
  HOME_DIR="$(get_setting "$HOME_ENV")"
  if [[ -n "$HOME_DIR" ]]; then HOME_SOURCE="$HOME_ENV"; fi
fi
if [[ -z "$HOME_DIR" ]]; then
  HOME_DIR="$(home_from_server "$(get_setting LLMA_VISION_SERVER)" || true)"
  if [[ -n "$HOME_DIR" ]]; then HOME_SOURCE='migrated from LLMA_VISION_SERVER'; fi
fi
if [[ -z "$HOME_DIR" ]]; then
  HOME_DIR="$(home_from_python "$(get_setting LLMA_VISION_PYTHON)" || true)"
  if [[ -n "$HOME_DIR" ]]; then HOME_SOURCE='migrated from LLMA_VISION_PYTHON'; fi
fi
if [[ -z "$HOME_DIR" ]]; then
  HOME_DIR="$HOME/.nexus/local-vision"
  HOME_SOURCE='default'
fi
HOME_DIR="$(realpath -m "$HOME_DIR")"

if [[ "$RUNTIME" == "modern" ]]; then
  ENTRY_RELATIVE='src/local_vision_server.py'
else
  ENTRY_RELATIVE='src/local_vision_stdio.py'
fi
ENTRY_PATH="$HOME_DIR/$ENTRY_RELATIVE"

if [[ $DRY_RUN -eq 1 ]]; then
  PLANNED_MODEL_DIR="$MODEL_DIR"
  MODEL_SOURCE='command line'
  if [[ "$RUNTIME" == "modern" && -z "$PLANNED_MODEL_DIR" ]]; then
    PLANNED_MODEL_DIR="$(get_setting "$MODEL_DIR_ENV")"
    if [[ -n "$PLANNED_MODEL_DIR" ]]; then
      MODEL_SOURCE="$MODEL_DIR_ENV"
    else
      PLANNED_MODEL_DIR="$HOME_DIR/models/Florence-2-base"
      MODEL_SOURCE='default'
    fi
  fi
  if [[ -n "$PLANNED_MODEL_DIR" ]]; then
    PLANNED_MODEL_DIR="$(realpath -m "$PLANNED_MODEL_DIR")"
  fi

  PLANNED_PYTHON="$PYTHON"
  if [[ -z "$PLANNED_PYTHON" ]]; then PLANNED_PYTHON="$(get_setting "$PYTHON_ENV")"; fi
  if [[ -z "$PLANNED_PYTHON" ]]; then PLANNED_PYTHON="$(get_setting LLMA_VISION_PYTHON)"; fi
  if [[ -z "$PLANNED_PYTHON" ]]; then PLANNED_PYTHON="$HOME_DIR/.venv/bin/python"; fi

  PERSIST_LIST="$RUNTIME_ENV=$RUNTIME, $HOME_ENV=$HOME_DIR, $PYTHON_ENV=$PLANNED_PYTHON"
  if [[ "$RUNTIME" == "modern" ]]; then
    PERSIST_LIST="$PERSIST_LIST, $MODEL_DIR_ENV=${PLANNED_MODEL_DIR:-}"
    REMOVE_LIST="${LEGACY_NAMES[*]}"
  else
    REMOVE_LIST="$MODEL_DIR_ENV"
    if [[ $REMOVE_LEGACY_VARS -eq 1 ]]; then
      REMOVE_LIST="$REMOVE_LIST ${LEGACY_NAMES[*]}"
    fi
  fi

  if [[ "$SOURCE_ROOT" != "$HOME_DIR" && $NO_DEPLOY -eq 0 ]]; then
    DEPLOY='yes'
  else
    DEPLOY='no'
  fi

  echo '[dry-run] No files or environment variables were changed.'
  echo "  RUNTIME  = $RUNTIME ($RUNTIME_SOURCE)"
  echo "  HOME     = $HOME_DIR ($HOME_SOURCE)"
  echo "  ENTRY    = $ENTRY_PATH"
  echo "  SOURCE   = $SOURCE_ROOT"
  echo "  DEPLOY   = $DEPLOY"
  echo "  PYTHON   = $PLANNED_PYTHON"
  if [[ "$RUNTIME" == "modern" ]]; then
    echo "  MODEL    = $PLANNED_MODEL_DIR ($MODEL_SOURCE; no cache fallback)"
  else
    echo '  MODEL    = user-level HuggingFace cache'
  fi
  echo "  PERSIST  = $PERSIST_LIST (via $ENV_FILE, sourced from ~/.profile and ~/.bashrc)"
  if [[ -n "$REMOVE_LIST" ]]; then
    echo "  REMOVE   = $REMOVE_LIST"
  else
    echo '  REMOVE   = none'
  fi
  if [[ $SKIP_SETUP -eq 1 ]]; then
    echo '  SETUP    = skipped (-skip-setup)'
  else
    if [[ "$RUNTIME" == "modern" ]]; then
      echo '  SETUP    = venv + dependencies + model (model dir)'
    else
      echo '  SETUP    = venv + dependencies + model (HF cache)'
    fi
  fi
  if [[ "$RUNTIME" == "modern" ]]; then
    echo '  SERVICE  = user/supervisor starts scripts/start.sh; coder attaches only; default port 9090'
  else
    echo '  SERVICE  = nexus-coder spawns the stdio helper; no port'
  fi
  exit 0
fi

# ---- deploy ----------------------------------------------------------------
if [[ "$SOURCE_ROOT" != "$HOME_DIR" && $NO_DEPLOY -eq 0 ]]; then
  mkdir -p "$HOME_DIR"
  echo "[deploy] Copying source to $HOME_DIR"
  # Excludes mirror install-nexus.ps1 / robocopy: .git, .venv, models,
  # __pycache__ anywhere, and compiled bytecode.
  tar -C "$SOURCE_ROOT" \
      --exclude='./.git' --exclude='./.venv' --exclude='./models' \
      --exclude='__pycache__' --exclude='*.pyc' \
      -cf - . | tar -C "$HOME_DIR" -xf - || fail "Failed to copy local-vision into $HOME_DIR"
fi

if [[ ! -f "$ENTRY_PATH" ]]; then
  if is_interactive; then
    read -rp "Deployment entry not found: $ENTRY_PATH. Select the deployment root that contains $ENTRY_RELATIVE [Enter to abort]: " picked
    if [[ -n "$picked" ]]; then
      HOME_DIR="$(realpath -m "$picked")"
      ENTRY_PATH="$HOME_DIR/$ENTRY_RELATIVE"
    fi
  fi
fi
if [[ ! -f "$ENTRY_PATH" ]]; then
  fail "Deployment entry not found: $ENTRY_PATH. Deploy the repository first, or pass -home <dir>."
fi

# ---- model directory (modern only) -----------------------------------------
if [[ "$RUNTIME" == "modern" ]]; then
  if [[ -z "$MODEL_DIR" ]]; then MODEL_DIR="$(get_setting "$MODEL_DIR_ENV")"; fi
  if [[ -z "$MODEL_DIR" ]]; then MODEL_DIR="$HOME_DIR/models/Florence-2-base"; fi
  MODEL_DIR="$(realpath -m "$MODEL_DIR")"
fi

# ---- venv / dependencies / weights ----------------------------------------
if [[ $SKIP_SETUP -eq 0 ]]; then
  SETUP_SH="$HOME_DIR/scripts/setup.sh"
  [[ -f "$SETUP_SH" ]] || SETUP_SH="$SOURCE_ROOT/scripts/setup.sh"
  [[ -f "$SETUP_SH" ]] || fail "setup.sh not found under $HOME_DIR or $SOURCE_ROOT"

  build_setup_args() {
    SETUP_ARGS=("--runtime" "$RUNTIME" "--home" "$HOME_DIR")
    if [[ "$RUNTIME" == "modern" ]]; then
      SETUP_ARGS+=("--model-dir" "$MODEL_DIR")
      # Modern links the model dir to the HF cache by default (single copy);
      # -no-link restores the old copy-or-download behaviour.
      if [[ $NO_LINK -eq 0 ]]; then SETUP_ARGS+=("--link"); fi
    fi
    if [[ -n "$PYTHON" ]]; then SETUP_ARGS+=("--python" "$PYTHON"); fi
    if [[ -n "$MIRROR" ]]; then SETUP_ARGS+=("--mirror" "$MIRROR"); fi
    if [[ -n "$PYPY_MIRROR" ]]; then SETUP_ARGS+=("--pypi-mirror" "$PYPY_MIRROR"); fi
    return 0
  }

  SETUP_EXIT=0
  build_setup_args
  if ! bash "$SETUP_SH" "${SETUP_ARGS[@]}"; then SETUP_EXIT=1; fi

  if [[ $SETUP_EXIT -ne 0 ]] && is_interactive; then
    read -rp "Setup failed. Enter the path to a Python 3.10+ interpreter [Enter to abort]: " picked
    if [[ -n "$picked" ]]; then
      PYTHON="$picked"
      build_setup_args
      SETUP_EXIT=0
      if ! bash "$SETUP_SH" "${SETUP_ARGS[@]}"; then SETUP_EXIT=1; fi
    fi
  fi
  if [[ $SETUP_EXIT -ne 0 ]]; then
    fail "local-vision setup failed. Fix the Python environment or re-run with -skip-setup."
  fi
fi

# ---- python ----------------------------------------------------------------
PYTHON_PATH="$PYTHON"
if [[ -z "$PYTHON_PATH" ]]; then PYTHON_PATH="$(get_setting "$PYTHON_ENV")"; fi
if [[ -z "$PYTHON_PATH" ]]; then PYTHON_PATH="$(get_setting LLMA_VISION_PYTHON)"; fi
if [[ -z "$PYTHON_PATH" ]]; then PYTHON_PATH="$HOME_DIR/.venv/bin/python"; fi

if [[ ! -e "$PYTHON_PATH" ]]; then
  if is_interactive; then
    read -rp "Python interpreter not found: $PYTHON_PATH. Enter the path to a Python 3.10+ interpreter [Enter to abort]: " picked
    if [[ -n "$picked" ]]; then PYTHON_PATH="$picked"; fi
  fi
fi
if [[ ! -e "$PYTHON_PATH" ]]; then
  fail "Python interpreter not found: $PYTHON_PATH. Create the venv first: ./scripts/setup.sh -runtime $RUNTIME -home $HOME_DIR"
fi
if ! "$PYTHON_PATH" --version >/dev/null 2>&1; then
  fail "Python interpreter is not runnable: $PYTHON_PATH"
fi

# ---- model directory validation --------------------------------------------
if [[ "$RUNTIME" == "modern" ]] && ! test_model_dir "$MODEL_DIR"; then
  if is_interactive; then
    read -rp "Model directory is missing or incomplete: $MODEL_DIR. Enter a complete Florence-2 snapshot directory [Enter to abort]: " picked
    if [[ -n "$picked" ]]; then MODEL_DIR="$(realpath -m "$picked")"; fi
  fi
  if ! test_model_dir "$MODEL_DIR"; then
    fail "Modern model directory is missing or incomplete: $MODEL_DIR. Run scripts/fetch_model.py --runtime modern --dest \"$MODEL_DIR\"."
  fi
fi

# ---- persist ----------------------------------------------------------------
SET_PAIRS=("$RUNTIME_ENV=$RUNTIME" "$HOME_ENV=$HOME_DIR" "$PYTHON_ENV=$PYTHON_PATH")
REMOVE_NAMES=()
if [[ "$RUNTIME" == "modern" ]]; then
  SET_PAIRS+=("$MODEL_DIR_ENV=$MODEL_DIR")
  REMOVE_NAMES=("${LEGACY_NAMES[@]}")
else
  REMOVE_NAMES+=("$MODEL_DIR_ENV")
  if [[ $REMOVE_LEGACY_VARS -eq 1 ]]; then
    REMOVE_NAMES+=("${LEGACY_NAMES[@]}")
  fi
fi

write_env_file
wire_profiles

for pair in "${SET_PAIRS[@]}"; do
  export "${pair%%=*}=${pair#*=}"
done
if [[ ${#REMOVE_NAMES[@]} -gt 0 ]]; then
  for name in "${REMOVE_NAMES[@]}"; do unset "$name"; done
fi

echo ''
echo '[OK] local-vision wired into nexus-coder'
echo "  $RUNTIME_ENV = $RUNTIME"
echo "  $HOME_ENV = $HOME_DIR"
echo "  $PYTHON_ENV = $PYTHON_PATH"
if [[ "$RUNTIME" == "modern" ]]; then
  echo "  $MODEL_DIR_ENV = $MODEL_DIR"
else
  echo '  model = user-level HuggingFace cache'
fi
echo ''
echo "Restart your shell (or run: . ~/.profile) to pick these up."
echo "[install] Persisted to $ENV_FILE"

if [[ "$RUNTIME" == "legacy" ]]; then
  echo 'Legacy runtime: nexus-coder spawns the stdio helper; no port is bound.'
  if [[ $REMOVE_LEGACY_VARS -eq 0 && $DETECTED_LEGACY -eq 1 ]]; then
    echo 'Old LLMA_VISION_* variables were kept for one release; add -remove-legacy-vars to delete them.'
  fi
else
  echo 'Modern runtime: start the HTTP service yourself (or under a supervisor):'
  echo "  ./scripts/start.sh -home \"$HOME_DIR\" -model-dir \"$MODEL_DIR\" -port 9090"
  echo 'nexus-coder only attaches to a healthy /health endpoint and never spawns it.'
fi
