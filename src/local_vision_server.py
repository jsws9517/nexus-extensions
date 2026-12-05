"""Florence-2 as a localhost HTTP service (modern runtime).

This project is deliberately standalone: it owns the model id, the offline-cache
verification and the transformers compatibility patch. Nothing here imports
nexus-coder (or any other host application), so the service can be deployed and
reused by any client that speaks the documented HTTP contract.

Endpoints
---------
  GET  /health              -> 200 {"status":"ready",...} | 503 {"status":"loading"|"failed",...}
  GET  /v1/models           -> OpenAI-style model list
  POST /v1/chat/completions -> OpenAI-style chat completion (image_url + text)
  POST /analyze             -> {"image": "<base64 or data URI>", "question": "..."}

Run
---
  python src/local_vision_server.py --runtime modern \
      --model-dir D:\\local-vision\\models\\Florence-2-base --port 9090

The model loads on a background thread so the port answers `/health` with
`loading` immediately; clients poll until `ready`. A cold start on CPU takes
roughly 15-25 s for microsoft/Florence-2-base, after which the process holds
~1.2 GB RSS until it is stopped (lifecycle is the caller's job).
"""

from __future__ import annotations

import argparse
import json
import sys
import time
import traceback

try:
    from . import local_vision_core as core
except ImportError:
    import local_vision_core as core  # type: ignore[no-redef]


def log(message: str) -> None:
    core.log(message)


def _parse_openai_request(req: dict) -> tuple[str, str]:
    """Return (image, text) from an OpenAI chat-completions body."""

    images, texts = [], []
    for message in req.get("messages") or []:
        content = message.get("content")
        if isinstance(content, str):
            texts.append(content)
        elif isinstance(content, list):
            for part in content:
                kind = part.get("type")
                if kind == "image_url":
                    images.append((part.get("image_url") or {}).get("url") or "")
                elif kind == "text":
                    texts.append(part.get("text") or "")
    return (images[0] if images else ""), "\n".join(t for t in texts if t)


def build_handler():
    from http.server import BaseHTTPRequestHandler
    from urllib.parse import urlparse

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            line = fmt % args
            # Health polling is every few hundred ms while the model loads.
            if "/health" not in line:
                log(line)

        def _send_json(self, code, payload, extra_headers=None):
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            for key, value in (extra_headers or {}).items():
                self.send_header(key, value)
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_GET(self):
            path = urlparse(self.path).path.rstrip("/") or "/"
            if path == "/health":
                payload = core.status()
                code = 200 if payload["status"] == "ready" else 503
                headers = (
                    {"Retry-After": "2"}
                    if payload["status"] == "loading"
                    else None
                )
                self._send_json(code, payload, headers)
                return
            if path in ("/v1/models", "/models"):
                self._send_json(200, {
                    "object": "list",
                    "data": [{
                        "id": "florence",
                        "object": "model",
                        "owned_by": "local",
                    }],
                })
                return
            self._send_json(404, {"error": {"message": f"Not found: {path}"}})

        def do_POST(self):
            path = urlparse(self.path).path.rstrip("/") or "/"
            if path not in ("/v1/chat/completions", "/chat/completions", "/analyze"):
                self._send_json(404, {"error": {"message": f"Not found: {path}"}})
                return

            state = core.status()
            if state["status"] != "ready":
                detail = state.get("error") or "model is still loading"
                self._send_json(
                    503, {"error": {"message": f"Local vision unavailable: {detail}"}}
                )
                return

            try:
                length = int(self.headers.get("Content-Length") or 0)
                req = json.loads(self.rfile.read(length) or b"{}")
            except Exception as exc:
                self._send_json(400, {"error": {"message": f"Invalid JSON body: {exc}"}})
                return

            try:
                if path == "/analyze":
                    image_value = req.get("image", "")
                    question = req.get("question", "")
                else:
                    image_value, question = _parse_openai_request(req)
                image = core.decode_image(image_value)
                max_tokens = int(req.get("max_tokens") or 512)
                content = core.analyze(image, question, max_new_tokens=max_tokens)
            except Exception as exc:
                log(f"Analyze failed: {type(exc).__name__}: {exc}")
                self._send_json(500, {"error": {
                    "message": f"{type(exc).__name__}: {exc}",
                    "traceback": traceback.format_exc(),
                }})
                return

            if path == "/analyze":
                self._send_json(200, {"content": content})
                return

            self._send_json(200, {
                "id": f"chatcmpl-local-{int(time.time() * 1000)}",
                "object": "chat.completion",
                "created": int(time.time()),
                "model": req.get("model") or "florence",
                "choices": [{
                    "index": 0,
                    "message": {"role": "assistant", "content": content},
                    "finish_reason": "stop",
                }],
                "usage": {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
            })

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Florence-2 localhost HTTP service (OpenAI-compatible)"
    )
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=9090)
    parser.add_argument("--model", default=core.model_store.DEFAULT_MODEL_ID)
    parser.add_argument(
        "--runtime",
        choices=(core.model_store.LEGACY_RUNTIME, core.model_store.MODERN_RUNTIME),
        default=None,
        help="legacy reads the HF cache; modern requires --model-dir",
    )
    parser.add_argument(
        "--model-dir",
        default=None,
        help="project-local snapshot directory (modern runtime; defaults to LOCAL_VISION_MODEL_DIR)",
    )
    args = parser.parse_args()

    core.configure(args.model, args.runtime, args.model_dir)
    core.load_async()

    from http.server import ThreadingHTTPServer

    server = ThreadingHTTPServer((args.host, args.port), build_handler())
    server.daemon_threads = True
    log(
        f"Listening on http://{args.host}:{args.port} "
        f"runtime={core.RUNTIME} layout={core.MODEL_LAYOUT} source={core.MODEL_SOURCE}"
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
