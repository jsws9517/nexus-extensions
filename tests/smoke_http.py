r"""End-to-end smoke test against a running local vision service.

Usage:
  .\.venv\Scripts\python.exe tests\smoke_http.py [--url http://127.0.0.1:9090]

Exits non-zero when the service is unreachable, not ready, or returns an empty
answer. Generates its own test image, so it needs no fixtures.
"""

import argparse
import base64
import io
import json
import sys
import time
import urllib.error
import urllib.request

from PIL import Image, ImageDraw


def request_json(url, payload=None, timeout=180):
    data = None
    headers = {}
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as res:
        return json.loads(res.read().decode("utf-8"))


def wait_ready(base, timeout_s=240):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            health = request_json(f"{base}/health", timeout=5)
            if health.get("status") == "ready":
                return health
        except (urllib.error.URLError, ConnectionError, TimeoutError, OSError):
            pass
        time.sleep(1)
    raise SystemExit(f"service at {base} did not become ready in {timeout_s}s")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://127.0.0.1:9090")
    parser.add_argument(
        "--expect-runtime",
        choices=("legacy", "modern"),
        default=None,
        help="fail unless /health reports this runtime",
    )
    args = parser.parse_args()
    base = args.url.rstrip("/")

    image = Image.new("RGB", (640, 240), "white")
    ImageDraw.Draw(image).text((40, 60), "HELLO LOCAL VISION 2026", fill="black")
    buf = io.BytesIO()
    image.save(buf, format="PNG")
    b64 = base64.b64encode(buf.getvalue()).decode("ascii")

    health = wait_ready(base)
    print("/health ->", json.dumps(health, ensure_ascii=False))
    for field in ("runtime", "modelLayout", "modelSource"):
        if not health.get(field):
            raise SystemExit(f"FAIL: /health is missing {field}")
    if args.expect_runtime and health.get("runtime") != args.expect_runtime:
        raise SystemExit(
            f"FAIL: expected runtime={args.expect_runtime}, got {health.get('runtime')}"
        )

    analyze = request_json(f"{base}/analyze", {"image": b64, "question": "Extract the text"})
    content = (analyze.get("content") or "").strip()
    print("/analyze ->", content)
    if not content:
        raise SystemExit("FAIL: /analyze returned empty content")

    chat = request_json(f"{base}/v1/chat/completions", {
        "model": "florence",
        "max_tokens": 128,
        "messages": [{
            "role": "user",
            "content": [
                {"type": "image_url", "image_url": {"url": "data:image/png;base64," + b64}},
                {"type": "text", "text": "Describe this image"},
            ],
        }],
    })
    chat_content = (chat.get("choices") or [{}])[0].get("message", {}).get("content", "")
    print("/v1/chat/completions ->", chat_content)
    if not chat_content:
        raise SystemExit("FAIL: chat completion returned empty content")

    print("OK")


if __name__ == "__main__":
    main()
