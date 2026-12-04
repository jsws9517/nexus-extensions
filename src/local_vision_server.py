"""Florence-2 as a localhost HTTP service.

This project is deliberately standalone: it owns the model id, the offline-cache
verification and the transformers compatibility patch. Nothing here imports
nexus-coder (or any other host application), so the service can be deployed and
reused by any client that speaks the documented HTTP contract.

Endpoints
---------
  GET  /health              -> 200 {"status":"ready"} | 503 {"status":"loading"|"failed"}
  GET  /v1/models           -> OpenAI-style model list
  POST /v1/chat/completions -> OpenAI-style chat completion (image_url + text)
  POST /analyze             -> {"image": "<base64 or data URI>", "question": "..."}

Run
---
  python src/local_vision_server.py --host 127.0.0.1 --port 9090

The model loads on a background thread so the port answers `/health` with
`loading` immediately; clients poll until `ready`. A cold start on CPU takes
roughly 15-25 s for microsoft/Florence-2-base, after which the process holds
~1.2 GB RSS until it is stopped (lifecycle is the caller's job).

Design notes
------------
  * stdlib only for HTTP (`http.server`): the venv already pays for torch; a
    second web framework would add a dependency for three routes.
  * fully offline: the snapshot must be cached, and `local_files_only=True`
    keeps huggingface from probing the network for "newer" files.
  * `attn_implementation="eager"` because the vendored Florence-2 remote code
    does not support the newer attention backends.
"""

import argparse
import base64
import io
import json
import os
import sys
import threading
import time
import traceback
import warnings

# Must be set before transformers/huggingface_hub are imported. The snapshot is
# cached; any network probe only adds minutes of timeouts.
os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")

warnings.filterwarnings("ignore")

import torch  # noqa: E402
from PIL import Image  # noqa: E402
from transformers import (  # noqa: E402
    AutoModelForCausalLM,
    AutoProcessor,
    PretrainedConfig,
)

import huggingface_hub  # noqa: E402

DEFAULT_MODEL_ID = "microsoft/Florence-2-base"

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

# The vendored modeling code reads this attribute; newer transformers removed it.
if not hasattr(PretrainedConfig, "forced_bos_token_id"):
    PretrainedConfig.forced_bos_token_id = None

MODEL_ID = DEFAULT_MODEL_ID

_model = None
_processor = None
_ready = False
_load_error = None
_infer_lock = threading.Lock()


def log(msg):
    sys.stderr.write(f"[local-vision] {msg}\n")
    sys.stderr.flush()


def verify_local_cache(model_id=MODEL_ID):
    """Validate that the snapshot is fully cached and loadable offline.

    Catches the two field failure modes:
      1. a stale `.no_exist` marker makes `local_files_only=True` refuse the
         (actually present) weights and fall back to a network fetch;
      2. a genuinely incomplete download (missing weight/config files).
    """
    try:
        repo_dir = huggingface_hub.snapshot_download(model_id, local_files_only=True)
    except Exception as e:
        raise FileNotFoundError(
            f"Florence-2 cache unavailable for offline load: {e}\n"
            f"Fix: download '{model_id}' once with network access "
            f"(python scripts/fetch_model.py), or remove any stale '.no_exist' "
            f"marker under your HF cache."
        )

    no_exist = os.path.join(repo_dir, "..", "..", ".no_exist")
    if os.path.exists(no_exist):
        raise FileNotFoundError(
            "Stale '.no_exist' marker found in the Florence-2 HF cache, which "
            "blocks offline loading. Delete it:\n"
            f"  {os.path.abspath(no_exist)}\n"
            "Then retry - the cached weights are actually present."
        )

    missing = [
        name for name in REQUIRED_SNAPSHOT_FILES
        if not os.path.exists(os.path.join(repo_dir, name))
    ]
    if missing:
        raise FileNotFoundError(
            "Florence-2 local cache is incomplete (missing files: "
            + ", ".join(missing)
            + "). Re-download the model with network access."
        )


def patch_florence_generation(model):
    """Guard the vendored `prepare_inputs_for_generation` on newer transformers.

    The remote modeling code was written for transformers ~4.41. Newer versions
    may pass a tuple with `None` entries as `past_key_values`, which made
    `past_key_values[0][0].shape[2]` raise "NoneType has no attribute 'shape'".
    """
    lm = getattr(model, "language_model", None)
    if lm is None or not hasattr(lm, "prepare_inputs_for_generation"):
        return

    def safe_prepare_inputs_for_generation(
        self,
        decoder_input_ids=None,
        past_key_values=None,
        attention_mask=None,
        decoder_attention_mask=None,
        head_mask=None,
        decoder_head_mask=None,
        cross_attn_head_mask=None,
        use_cache=None,
        encoder_outputs=None,
        **kwargs,
    ):
        pk = past_key_values
        if pk is not None:
            try:
                _ = pk[0][0].shape[2]
            except (TypeError, IndexError, AttributeError):
                pk = None
        if pk is not None and decoder_input_ids is not None:
            past_length = pk[0][0].shape[2]
            remove_prefix = (
                past_length if decoder_input_ids.shape[1] > past_length
                else decoder_input_ids.shape[1] - 1
            )
            decoder_input_ids = decoder_input_ids[:, remove_prefix:]
        return {
            "input_ids": None,
            "encoder_outputs": encoder_outputs,
            "past_key_values": past_key_values,
            "decoder_input_ids": decoder_input_ids,
            "attention_mask": attention_mask,
            "decoder_attention_mask": decoder_attention_mask,
            "head_mask": head_mask,
            "decoder_head_mask": decoder_head_mask,
            "cross_attn_head_mask": cross_attn_head_mask,
            "use_cache": use_cache,
        }

    lm.prepare_inputs_for_generation = safe_prepare_inputs_for_generation.__get__(lm)


def _load_model():
    global _model, _processor, _ready, _load_error
    try:
        log(f"Loading {MODEL_ID}...")
        verify_local_cache()
        t0 = time.time()
        _model = AutoModelForCausalLM.from_pretrained(
            MODEL_ID,
            trust_remote_code=True,
            local_files_only=True,
            attn_implementation="eager",
        )
        patch_florence_generation(_model)
        _processor = AutoProcessor.from_pretrained(
            MODEL_ID, trust_remote_code=True, local_files_only=True
        )
        log(f"Model loaded in {time.time() - t0:.1f}s")
        _ready = True
    except Exception as e:
        _load_error = f"{type(e).__name__}: {e}"
        log(f"Model load failed: {_load_error}\n{traceback.format_exc()}")


def _task_for(question):
    """Pick the Florence-2 task token from the caller's question.

    `<OCR>` for text-extraction requests, `<DETAILED_CAPTION>` otherwise.
    """
    q = (question or "").lower()
    ocr_hints = (
        "ocr", "text", "\u6587\u5b57", "\u6587\u672c", "\u63d0\u53d6",
        "\u8bc6\u522b", "read the", "extract", "transcribe",
    )
    return "<OCR>" if any(h in q for h in ocr_hints) else "<DETAILED_CAPTION>"


def analyze(image, question, max_new_tokens=512):
    task = _task_for(question)
    with _infer_lock:
        inputs = _processor(text=task, images=image, return_tensors="pt")
        with torch.no_grad():
            generated_ids = _model.generate(
                input_ids=inputs["input_ids"],
                pixel_values=inputs["pixel_values"],
                max_new_tokens=int(max_new_tokens),
                num_beams=1,
                do_sample=False,
                use_cache=False,
            )
        raw = _processor.batch_decode(generated_ids, skip_special_tokens=False)[0]
        try:
            parsed = _processor.post_process_generation(
                raw, task=task, image_size=(image.width, image.height)
            )
            return str(parsed.get(task, raw)).strip()
        except Exception:
            return raw.replace(task, "").strip()


def _decode_image(value):
    if not value:
        raise ValueError("No image data")
    if value.startswith("data:"):
        _, _, value = value.partition(",")
    return Image.open(io.BytesIO(base64.b64decode(value))).convert("RGB")


def _parse_openai_request(req):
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
                if _ready:
                    self._send_json(200, {"status": "ready", "model": MODEL_ID})
                elif _load_error:
                    self._send_json(503, {"status": "failed", "error": _load_error})
                else:
                    self._send_json(
                        503,
                        {"status": "loading", "model": MODEL_ID},
                        {"Retry-After": "2"},
                    )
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

            if not _ready:
                detail = _load_error or "model is still loading"
                self._send_json(
                    503, {"error": {"message": f"Local vision unavailable: {detail}"}}
                )
                return

            try:
                length = int(self.headers.get("Content-Length") or 0)
                req = json.loads(self.rfile.read(length) or b"{}")
            except Exception as e:
                self._send_json(400, {"error": {"message": f"Invalid JSON body: {e}"}})
                return

            try:
                if path == "/analyze":
                    image_value = req.get("image", "")
                    question = req.get("question", "")
                else:
                    image_value, question = _parse_openai_request(req)
                image = _decode_image(image_value)
                max_tokens = int(req.get("max_tokens") or 512)
                content = analyze(image, question, max_new_tokens=max_tokens)
            except Exception as e:
                log(f"Analyze failed: {type(e).__name__}: {e}")
                self._send_json(500, {"error": {
                    "message": f"{type(e).__name__}: {e}",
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


def main():
    global MODEL_ID

    parser = argparse.ArgumentParser(
        description="Florence-2 localhost HTTP service (OpenAI-compatible)"
    )
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=9090)
    parser.add_argument("--model", default=DEFAULT_MODEL_ID)
    args = parser.parse_args()

    MODEL_ID = args.model

    from http.server import ThreadingHTTPServer

    threading.Thread(target=_load_model, name="florence-load", daemon=True).start()

    server = ThreadingHTTPServer((args.host, args.port), build_handler())
    server.daemon_threads = True
    log(f"Listening on http://{args.host}:{args.port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
