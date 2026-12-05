r"""End-to-end smoke test for the legacy stdio helper.

Usage:
  .\.venv\Scripts\python.exe tests\smoke_stdio.py
  .\.venv\Scripts\python.exe tests\smoke_stdio.py --runtime modern --model-dir D:\models\florence

Spawns the helper, waits for the ready event, sends one generated image, and
requires a non-empty answer. Exits non-zero on timeout or protocol errors.
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import queue
import subprocess
import sys
import threading
import time

from PIL import Image, ImageDraw

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _reader(stream, sink: queue.Queue) -> None:
    for line in stream:
        sink.put(line.rstrip("\n"))


def _wait_for(sink: queue.Queue, predicate, timeout_s: float, what: str):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            line = sink.get(timeout=0.2)
        except queue.Empty:
            continue
        if not line.strip():
            continue
        try:
            payload = json.loads(line)
        except json.JSONDecodeError:
            print(f"[stdio] {line}")
            continue
        if predicate(payload):
            return payload
    raise SystemExit(f"timed out waiting for {what}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--python",
        default=os.path.join(ROOT, ".venv", "Scripts", "python.exe"),
    )
    parser.add_argument("--runtime", choices=("legacy", "modern"), default="legacy")
    parser.add_argument("--model-dir", default=None)
    parser.add_argument("--timeout", type=float, default=240)
    args = parser.parse_args()

    command = [
        args.python,
        os.path.join(ROOT, "src", "local_vision_stdio.py"),
        "--runtime",
        args.runtime,
    ]
    if args.model_dir:
        command += ["--model-dir", args.model_dir]

    proc = subprocess.Popen(
        command,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        bufsize=1,
    )

    stdout_queue: queue.Queue = queue.Queue()
    threading.Thread(
        target=_reader, args=(proc.stdout, stdout_queue), daemon=True
    ).start()
    threading.Thread(
        target=_reader, args=(proc.stderr, queue.Queue()), daemon=True
    ).start()

    try:
        ready = _wait_for(
            stdout_queue,
            lambda payload: payload.get("event") in ("ready", "failed"),
            args.timeout,
            "ready/failed event",
        )
        print("[stdio] ready ->", json.dumps(ready, ensure_ascii=False))
        if ready.get("event") == "failed":
            raise SystemExit(f"FAIL: helper failed to load: {ready.get('error')}")
        if not ready.get("runtime"):
            raise SystemExit("FAIL: ready event is missing runtime")

        image = Image.new("RGB", (640, 240), "white")
        ImageDraw.Draw(image).text((40, 60), "HELLO LOCAL VISION 2026", fill="black")
        buffer = io.BytesIO()
        image.save(buffer, format="PNG")
        image_b64 = base64.b64encode(buffer.getvalue()).decode("ascii")

        request = {"id": "smoke-1", "image": image_b64, "question": "Extract the text"}
        proc.stdin.write(json.dumps(request) + "\n")
        proc.stdin.flush()

        response = _wait_for(
            stdout_queue,
            lambda payload: payload.get("id") == "smoke-1",
            args.timeout,
            "analysis response",
        )
        if response.get("error"):
            raise SystemExit(f"FAIL: {response['error']}")
        content = (response.get("content") or "").strip()
        print("[stdio] content ->", content)
        if not content:
            raise SystemExit("FAIL: helper returned empty content")

        proc.stdin.write(json.dumps({"cmd": "shutdown"}) + "\n")
        proc.stdin.flush()
        print("OK")
        return 0
    finally:
        try:
            proc.stdin.close()
        except Exception:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()


if __name__ == "__main__":
    sys.exit(main())
