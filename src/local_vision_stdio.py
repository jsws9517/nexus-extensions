"""Legacy stdio transport for Florence-2.

The protocol is intentionally small: one JSON object per line on stdin, one JSON
object per line on stdout. Diagnostics go to stderr so stdout stays parseable.

    -> {"id": "1", "image": "<base64>", "question": "Extract the text"}
    <- {"id": "1", "content": "..."}
    <- {"id": "1", "error": "...", "traceback": "..."}

Before serving requests the helper emits ``{"event": "ready"}`` (or
``{"event": "failed", "error": "..."}``) so the parent does not need to parse
human-readable logs. ``{"cmd": "shutdown"}`` stops the loop.
"""

from __future__ import annotations

import argparse
import json
import sys
import traceback

try:
    from . import local_vision_core as core
except ImportError:
    import local_vision_core as core  # type: ignore[no-redef]


def emit(payload: dict) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def handle_request(req: dict, analyze_fn=None, decode_fn=None) -> dict | None:
    """Turn one request object into one response object.

    ``analyze_fn`` / ``decode_fn`` are injectable so the framing can be tested
    without torch. A ``shutdown`` command returns ``None``.
    """

    if not isinstance(req, dict):
        raise ValueError("Request must be a JSON object")
    if req.get("cmd") == "shutdown":
        return None

    analyze_fn = analyze_fn or core.analyze
    decode_fn = decode_fn or core.decode_image

    image_value = (
        req.get("image")
        or req.get("image_b64")
        or req.get("image_base64")
        or ""
    )
    if not image_value:
        raise ValueError("No image data")

    question = req.get("question") or ""
    max_tokens = int(req.get("max_tokens") or 512)
    content = analyze_fn(
        decode_fn(image_value), question, max_new_tokens=max_tokens
    )

    response: dict = {"content": content}
    if "id" in req:
        response["id"] = req["id"]
    return response


def main() -> int:
    # The parent normally sets PYTHONIOENCODING=utf-8. Reconfigure anyway so a
    # manual debug run on a non-UTF-8 Windows console cannot corrupt the JSON
    # framing (questions may be Chinese, answers certainly can be).
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass

    parser = argparse.ArgumentParser(
        description="Legacy Florence-2 stdio helper (JSON lines)"
    )
    parser.add_argument("--model", default=core.model_store.DEFAULT_MODEL_ID)
    parser.add_argument(
        "--runtime",
        choices=(core.model_store.LEGACY_RUNTIME, core.model_store.MODERN_RUNTIME),
        default=None,
    )
    parser.add_argument("--model-dir", default=None)
    args = parser.parse_args()

    core.configure(args.model, args.runtime, args.model_dir)
    try:
        core.load()
    except Exception as exc:
        emit({"event": "failed", "error": str(exc)})
        return 1

    emit(
        {
            "event": "ready",
            "runtime": core.RUNTIME,
            "modelLayout": core.MODEL_LAYOUT,
            "modelSource": core.MODEL_SOURCE,
        }
    )

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue

        request: dict = {}
        try:
            request = json.loads(line)
            response = handle_request(request)
        except Exception as exc:
            response = {
                "error": str(exc),
                "traceback": traceback.format_exc(),
            }
            if isinstance(request, dict) and "id" in request:
                response["id"] = request["id"]
        else:
            if response is None:
                break

        emit(response)

    return 0


if __name__ == "__main__":
    sys.exit(main())
