r"""Prepare the Florence-2 snapshot for the selected runtime.

``legacy`` (default)
    Populate the user-level HuggingFace cache. The stdio helper loads from there.

``modern``
    Materialise a self-contained snapshot under an explicit directory. Before
    downloading, reuse an already-complete directory (the current checkout, an
    existing deployment, or the HF cache) so switching runtimes never forces a
    re-download. With ``--link`` a complete HF-cache snapshot is linked (a
    Windows junction, a symlink elsewhere) instead of copied, so the cache
    remains the single copy of the weights.

Usage:
  .\.venv\Scripts\python.exe scripts\fetch_model.py
  .\.venv\Scripts\python.exe scripts\fetch_model.py --runtime modern --dest <dir>
  .\.venv\Scripts\python.exe scripts\fetch_model.py --runtime modern --dest <dir> --from-cache
  .\.venv\Scripts\python.exe scripts\fetch_model.py --runtime modern --dest <dir> --link
  .\.venv\Scripts\python.exe scripts\fetch_model.py --runtime modern --dest <dir> --reuse D:\old\Florence-2-base
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(PROJECT_ROOT, "src"))

try:
    from . import model_store
except ImportError:
    import model_store  # type: ignore[no-redef]

MODEL_ID = model_store.DEFAULT_MODEL_ID
DEFAULT_DEST = os.path.join(PROJECT_ROOT, "models", "Florence-2-base")


def _complete(directory: str) -> bool:
    return os.path.isdir(directory) and not model_store.missing_snapshot_files(directory)


def _check_complete(directory: str, hint: str) -> None:
    missing = model_store.missing_snapshot_files(directory)
    if missing:
        raise RuntimeError(
            "Snapshot is incomplete (missing files: "
            + ", ".join(missing)
            + f"). {hint}"
        )


def _copy_snapshot(source: str, dest: str) -> None:
    print(f"Reusing {source}\n      -> {dest} (no network)", flush=True)
    os.makedirs(dest, exist_ok=True)
    shutil.copytree(source, dest, dirs_exist_ok=True)
    _check_complete(dest, "Copy the missing files from a complete snapshot.")


def _link_snapshot(source: str, dest: str) -> None:
    """Point ``dest`` at an existing complete snapshot instead of copying it.

    The HuggingFace cache stays the single copy of the weights: on Windows the
    destination becomes a junction (``mklink /J``, no admin required), on other
    platforms a directory symlink. A non-empty real directory is never touched
    so an in-progress download is safe.
    """
    import subprocess

    source = os.path.realpath(source)
    dest = os.path.abspath(dest)
    if os.path.abspath(source) == dest:
        print(f"Already present: {dest}", flush=True)
        return
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    if os.path.islink(dest):
        os.unlink(dest)
    elif os.path.isdir(dest):
        if os.listdir(dest):
            raise RuntimeError(
                f"Refusing to link over a non-empty directory: {dest}. "
                "Remove it or point --dest elsewhere."
            )
        os.rmdir(dest)
    elif os.path.exists(dest):
        os.remove(dest)

    if os.name == "nt":
        subprocess.check_call(["cmd", "/c", "mklink", "/J", dest, source])
    else:
        os.symlink(source, dest, target_is_directory=True)
    print(
        f"Linked {dest}\n      -> {source} "
        "(no network; single copy kept in the cache)",
        flush=True,
    )


def _cached_snapshot(model_id: str) -> str | None:
    try:
        cached = model_store.cached_snapshot(model_id)
    except Exception:
        return None
    return cached if _complete(cached) else None


def _download_to_project(model_id: str, dest: str) -> None:
    from huggingface_hub import snapshot_download

    os.environ.setdefault("HF_HUB_DISABLE_SYMLINKS_WARNING", "1")
    print(f"Downloading {model_id} into {dest}...", flush=True)
    snapshot_download(repo_id=model_id, local_dir=dest)
    _check_complete(
        dest,
        "Re-run without --from-cache so the missing files can be downloaded.",
    )


def _prepare_legacy(model_id: str) -> None:
    try:
        cached = model_store.verify_cache(model_id)
    except FileNotFoundError:
        cached = None
    if cached:
        print(f"Already present in the HF cache: {cached}")
        return

    from transformers import AutoModelForCausalLM, AutoProcessor

    print(f"Downloading {model_id} into the HF cache...", flush=True)
    AutoModelForCausalLM.from_pretrained(model_id, trust_remote_code=True)
    AutoProcessor.from_pretrained(model_id, trust_remote_code=True)
    print("Done. The stdio helper can load from the HF cache offline.")


def _prepare_modern(
    model_id: str,
    dest: str,
    from_cache: bool,
    reuse_dirs: list[str],
    link: bool,
) -> None:
    dest = os.path.abspath(dest)
    if _complete(dest):
        print(f"Already present: {dest}")
        return

    if from_cache:
        cached = _cached_snapshot(model_id)
        if not cached:
            raise RuntimeError(
                "No complete Florence-2 snapshot in the HF cache. "
                "Run once with network access (without --from-cache)."
            )
        _copy_snapshot(cached, dest)
        return

    if link:
        cached = _cached_snapshot(model_id)
        if cached:
            _link_snapshot(cached, dest)
            return
        # No cache yet: fall through so the weights are still obtained (via a
        # reuse dir or a download), but --link never forces a re-download.

    for candidate in reuse_dirs:
        candidate = os.path.abspath(candidate)
        if candidate == dest or not _complete(candidate):
            continue
        _copy_snapshot(candidate, dest)
        return

    cached = _cached_snapshot(model_id)
    if cached:
        _copy_snapshot(cached, dest)
        return

    _download_to_project(model_id, dest)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", default=MODEL_ID)
    parser.add_argument(
        "--runtime",
        choices=(model_store.LEGACY_RUNTIME, model_store.MODERN_RUNTIME),
        default=model_store.LEGACY_RUNTIME,
    )
    parser.add_argument(
        "--cache",
        action="store_true",
        help="alias for --runtime legacy (HF cache only)",
    )
    parser.add_argument(
        "--dest",
        default=DEFAULT_DEST,
        help="modern runtime snapshot directory (default: models/Florence-2-base)",
    )
    parser.add_argument(
        "--from-cache",
        action="store_true",
        help="copy an already-complete HF cache; never download",
    )
    parser.add_argument(
        "--link",
        action="store_true",
        help="link --dest to a complete HF-cache snapshot (Windows junction / "
        "directory symlink) instead of copying the weights; the cache stays the "
        "single copy. Falls back to download when no cache snapshot exists.",
    )
    parser.add_argument(
        "--reuse",
        action="append",
        default=[],
        metavar="DIR",
        help="additional complete snapshot directory to copy from",
    )
    args = parser.parse_args()

    if args.cache and args.runtime == model_store.MODERN_RUNTIME:
        parser.error("--cache cannot be combined with --runtime modern")
    runtime = model_store.LEGACY_RUNTIME if args.cache else args.runtime

    if runtime == model_store.LEGACY_RUNTIME:
        if os.path.abspath(args.dest) != os.path.abspath(DEFAULT_DEST):
            print("--dest is ignored in legacy runtime (weights live in the HF cache)")
        _prepare_legacy(args.model)
        return 0

    reuse = [DEFAULT_DEST] + list(args.reuse)
    _prepare_modern(args.model, args.dest, args.from_cache, reuse, args.link)
    print(f"Done. Start the modern service with:\n  python src/local_vision_server.py --runtime modern --model-dir {os.path.abspath(args.dest)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
