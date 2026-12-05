"""Runtime and model-source resolution shared by every local-vision entrypoint.

Two runtimes exist during the transition:

``legacy``
    The original stdio helper. Florence-2 is loaded from the user-level
    HuggingFace cache (``microsoft/Florence-2-base``).

``modern``
    The standalone HTTP service. Florence-2 is loaded from an explicit
    ``LOCAL_VISION_MODEL_DIR``; there is no implicit fallback to the cache.

This module deliberately imports neither torch nor transformers so the layout
rules can be unit-tested without a multi-GB environment.
"""

from __future__ import annotations

import os
import sys

DEFAULT_MODEL_ID = "microsoft/Florence-2-base"

RUNTIME_ENV = "LOCAL_VISION_RUNTIME"
HOME_ENV = "LOCAL_VISION_HOME"
MODEL_DIR_ENV = "LOCAL_VISION_MODEL_DIR"
PYTHON_ENV = "LOCAL_VISION_PYTHON"
STDIO_ENV = "LOCAL_VISION_STDIO"
SERVER_ENV = "LOCAL_VISION_SERVER"
IDLE_ENV = "LOCAL_VISION_IDLE_MS"

LEGACY_RUNTIME = "legacy"
MODERN_RUNTIME = "modern"
VALID_RUNTIMES = (LEGACY_RUNTIME, MODERN_RUNTIME)

# Files that must exist in the resolved snapshot for an offline load.
REQUIRED_SNAPSHOT_FILES = [
    "config.json",
    "model.safetensors",
    "preprocessor_config.json",
    "processing_florence2.py",
    "modeling_florence2.py",
    "tokenizer.json",
    "tokenizer_config.json",
]

_runtime_warned = False
_deprecated_warned: set[str] = set()


def log(message: str) -> None:
    sys.stderr.write(f"[local-vision] {message}\n")
    sys.stderr.flush()


def _warn_deprecated(name: str) -> None:
    if name in _deprecated_warned:
        return
    _deprecated_warned.add(name)
    log(f"{name} is deprecated; use LOCAL_VISION_HOME / LOCAL_VISION_PYTHON instead")


def _abs(path: str) -> str:
    return os.path.abspath(os.path.expanduser(path))


def get_runtime(cli_value: str | None = None) -> str:
    """Return ``legacy`` or ``modern``.

    Precedence: explicit CLI value, then the environment, then ``legacy``.
    An unknown value is treated as ``legacy`` with a one-time warning so a typo
    cannot silently select the new architecture.
    """

    global _runtime_warned
    raw = cli_value if cli_value is not None else os.environ.get(RUNTIME_ENV)
    value = (raw or "").strip().lower()
    if not value:
        return LEGACY_RUNTIME
    if value in VALID_RUNTIMES:
        return value
    if not _runtime_warned:
        _runtime_warned = True
        log(f"Unknown {RUNTIME_ENV}={raw!r}; falling back to {LEGACY_RUNTIME}")
    return LEGACY_RUNTIME


def default_home() -> str:
    base = (
        os.environ.get("USERPROFILE")
        or os.environ.get("HOME")
        or os.path.expanduser("~")
    )
    return os.path.join(base, ".nexus", "local-vision")


def _derive_home_from_server(path: str | None) -> str | None:
    if not path:
        return None
    full = _abs(path)
    if os.path.basename(full).lower() != "local_vision_server.py":
        return None
    return os.path.dirname(os.path.dirname(full))


def _derive_home_from_python(path: str | None) -> str | None:
    if not path:
        return None
    full = _abs(path).replace("\\", "/")
    marker = "/.venv/"
    index = full.lower().find(marker)
    if index <= 0:
        return None
    return full[:index].replace("/", os.sep)


def resolve_home(cli_home: str | None = None) -> str:
    """Resolve the deployment root.

    The script's own location is intentionally NOT a candidate. A ps1 placed in
    ``~/.nexus/scripts`` must not silently turn ``~/.nexus`` into the deployment
    root; the root comes from an explicit value, persisted configuration, the old
    variables (one-release migration), or the default.
    """

    if cli_home and cli_home.strip():
        return _abs(cli_home.strip())

    env_home = (os.environ.get(HOME_ENV) or "").strip()
    if env_home:
        return _abs(env_home)

    derived = _derive_home_from_server(
        (os.environ.get("LLMA_VISION_SERVER") or "").strip()
    )
    if derived:
        _warn_deprecated("LLMA_VISION_SERVER")
        return derived

    derived = _derive_home_from_python(
        (os.environ.get("LLMA_VISION_PYTHON") or "").strip()
    )
    if derived:
        _warn_deprecated("LLMA_VISION_PYTHON")
        return derived

    return default_home()


def resolve_python(home: str, cli_python: str | None = None) -> str:
    if cli_python and cli_python.strip():
        return _abs(cli_python.strip())

    env_python = (os.environ.get(PYTHON_ENV) or "").strip()
    if env_python:
        return _abs(env_python)

    legacy_python = (os.environ.get("LLMA_VISION_PYTHON") or "").strip()
    if legacy_python:
        _warn_deprecated("LLMA_VISION_PYTHON")
        return _abs(legacy_python)

    if os.name == "nt":
        return os.path.join(home, ".venv", "Scripts", "python.exe")
    return os.path.join(home, ".venv", "bin", "python")


def resolve_stdio(home: str, cli_stdio: str | None = None) -> str:
    if cli_stdio and cli_stdio.strip():
        return _abs(cli_stdio.strip())
    env_stdio = (os.environ.get(STDIO_ENV) or "").strip()
    if env_stdio:
        return _abs(env_stdio)
    return os.path.join(home, "src", "local_vision_stdio.py")


def resolve_server(home: str, cli_server: str | None = None) -> str:
    if cli_server and cli_server.strip():
        return _abs(cli_server.strip())
    env_server = (os.environ.get(SERVER_ENV) or "").strip()
    if env_server:
        return _abs(env_server)
    return os.path.join(home, "src", "local_vision_server.py")


def missing_snapshot_files(directory: str) -> list[str]:
    return [
        name
        for name in REQUIRED_SNAPSHOT_FILES
        if not os.path.isfile(os.path.join(directory, name))
    ]


def verify_snapshot(directory: str) -> None:
    missing = missing_snapshot_files(directory)
    if missing:
        raise FileNotFoundError(
            "Florence-2 snapshot is incomplete (missing files: "
            + ", ".join(missing)
            + f"). Directory: {directory}. "
            "Run scripts/fetch_model.py again, or point at a complete snapshot."
        )


def cached_snapshot(model_id: str) -> str:
    """Resolve an already-downloaded HF snapshot without touching the network."""

    import huggingface_hub

    return huggingface_hub.snapshot_download(
        repo_id=model_id, local_files_only=True
    )


def verify_cache(model_id: str) -> str:
    """Validate the user-level HF cache for ``model_id``."""

    try:
        repo_dir = cached_snapshot(model_id)
    except Exception as exc:
        raise FileNotFoundError(
            f"Florence-2 cache unavailable for offline load: {exc}\n"
            f"Download '{model_id}' once with network access: "
            "python scripts/fetch_model.py --runtime legacy"
        ) from exc

    # The stale marker makes local_files_only refuse otherwise-present weights.
    no_exist = os.path.join(repo_dir, "..", "..", ".no_exist")
    if os.path.exists(no_exist):
        raise FileNotFoundError(
            "Stale '.no_exist' marker found in the Florence-2 HF cache, which "
            "blocks offline loading. Delete it:\n"
            f"  {os.path.abspath(no_exist)}\n"
            "Then retry - the cached weights are actually present."
        )

    verify_snapshot(repo_dir)
    return repo_dir


def resolve_model_source(
    runtime: str,
    model_id: str = DEFAULT_MODEL_ID,
    model_dir: str | None = None,
) -> str:
    """Return the value to pass to ``from_pretrained``.

    ``legacy`` always returns the repo id so transformers reads the HF cache.
    ``modern`` requires an explicit directory and validates it before the loader
    starts; a missing or partial directory is an error, never a silent fallback.
    """

    runtime = get_runtime(runtime)

    if runtime == LEGACY_RUNTIME:
        configured = model_dir or os.environ.get(MODEL_DIR_ENV)
        if configured:
            log(f"{MODEL_DIR_ENV} is ignored in legacy runtime ({configured})")
        return model_id

    configured = (model_dir or os.environ.get(MODEL_DIR_ENV) or "").strip()
    if not configured:
        raise FileNotFoundError(
            "Modern runtime requires LOCAL_VISION_MODEL_DIR (or --model-dir). "
            "Example: LOCAL_VISION_MODEL_DIR=D:\\local-vision\\models\\Florence-2-base "
            "and start the service with scripts/start.ps1."
        )

    directory = _abs(configured)
    if not os.path.isdir(directory):
        raise FileNotFoundError(
            f"Modern model directory does not exist: {directory}. "
            "Run scripts/fetch_model.py --runtime modern --dest <dir> first."
        )
    verify_snapshot(directory)
    return directory


def layout_for_source(source: str) -> str:
    return "project" if source and os.path.isdir(source) else "cache"
