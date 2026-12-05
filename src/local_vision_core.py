"""Shared Florence-2 loader and inference core.

Both transports (the legacy stdio helper and the modern HTTP service) use this
module, so OCR routing and generation parameters cannot drift between them.
Torch/transformers are imported lazily: importing this module is cheap, and the
layout tests never trigger a model load.
"""

from __future__ import annotations

import io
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

try:  # running as a module (`python -m src.local_vision_server`)
    from . import model_store
except ImportError:  # running as a script (`python src/local_vision_server.py`)
    import model_store  # type: ignore[no-redef]


MODEL_ID = model_store.DEFAULT_MODEL_ID
RUNTIME = model_store.LEGACY_RUNTIME
MODEL_SOURCE: str | None = MODEL_ID
MODEL_LAYOUT = "cache"

_model = None
_processor = None
_ready = False
_load_error: str | None = None
_infer_lock = threading.Lock()


def log(message: str) -> None:
    sys.stderr.write(f"[local-vision] {message}\n")
    sys.stderr.flush()


def configure(
    model_id: str | None = None,
    runtime: str | None = None,
    model_dir: str | None = None,
) -> str | None:
    """Resolve the runtime and model source without loading the weights."""

    global MODEL_ID, RUNTIME, MODEL_SOURCE, MODEL_LAYOUT, _load_error
    global _model, _processor, _ready

    MODEL_ID = model_id or model_store.DEFAULT_MODEL_ID
    RUNTIME = model_store.get_runtime(runtime)
    MODEL_LAYOUT = "project" if RUNTIME == model_store.MODERN_RUNTIME else "cache"
    MODEL_SOURCE = MODEL_ID
    _model = None
    _processor = None
    _ready = False
    _load_error = None

    try:
        MODEL_SOURCE = model_store.resolve_model_source(
            RUNTIME, MODEL_ID, model_dir
        )
        MODEL_LAYOUT = model_store.layout_for_source(MODEL_SOURCE)
    except Exception as exc:
        configured = (model_dir or os.environ.get(model_store.MODEL_DIR_ENV) or "").strip()
        MODEL_SOURCE = os.path.abspath(configured) if configured else MODEL_ID
        _load_error = f"{type(exc).__name__}: {exc}"
        log(f"Model configuration failed: {_load_error}")

    log(f"runtime={RUNTIME} layout={MODEL_LAYOUT} source={MODEL_SOURCE}")
    return MODEL_SOURCE


def status() -> dict:
    payload = {
        "model": MODEL_ID,
        "runtime": RUNTIME,
        "modelLayout": MODEL_LAYOUT,
        "modelSource": MODEL_SOURCE,
    }
    if _ready:
        payload["status"] = "ready"
    elif _load_error:
        payload["status"] = "failed"
        payload["error"] = _load_error
    else:
        payload["status"] = "loading"
    return payload


def patch_florence_generation(model) -> None:
    """Guard the vendored ``prepare_inputs_for_generation`` on newer transformers.

    The remote modeling code was written for transformers ~4.41. Newer versions
    may pass a tuple with ``None`` entries as ``past_key_values``, which made
    ``past_key_values[0][0].shape[2]`` raise "NoneType has no attribute 'shape'".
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
                past_length
                if decoder_input_ids.shape[1] > past_length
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


def load() -> None:
    """Load the model synchronously. Raises on failure and records the error."""

    global _model, _processor, _ready, _load_error

    if _ready:
        return

    try:
        if _load_error:
            raise RuntimeError(_load_error)

        if RUNTIME == model_store.LEGACY_RUNTIME:
            model_store.verify_cache(MODEL_ID)
        else:
            model_store.verify_snapshot(str(MODEL_SOURCE))

        import torch  # noqa: F401  (validated here so config errors surface first)
        from transformers import (
            AutoModelForCausalLM,
            AutoProcessor,
            PretrainedConfig,
        )

        if not hasattr(PretrainedConfig, "forced_bos_token_id"):
            PretrainedConfig.forced_bos_token_id = None

        log(f"Loading {MODEL_SOURCE}...")
        started = time.time()
        _model = AutoModelForCausalLM.from_pretrained(
            MODEL_SOURCE,
            trust_remote_code=True,
            local_files_only=True,
            attn_implementation="eager",
        )
        patch_florence_generation(_model)
        _processor = AutoProcessor.from_pretrained(
            MODEL_SOURCE, trust_remote_code=True, local_files_only=True
        )
        log(f"Model loaded in {time.time() - started:.1f}s")
        _ready = True
    except Exception as exc:
        _load_error = f"{type(exc).__name__}: {exc}"
        log(f"Model load failed: {_load_error}\n{traceback.format_exc()}")
        raise


def load_async() -> threading.Thread:
    def runner() -> None:
        try:
            load()
        except Exception:
            # The status endpoint / stdio ready event already carries the error.
            pass

    thread = threading.Thread(target=runner, name="florence-load", daemon=True)
    thread.start()
    return thread


def _task_for(question: str | None) -> str:
    """Pick the Florence-2 task token from the caller's question.

    ``<OCR>`` for text-extraction requests, ``<DETAILED_CAPTION>`` otherwise.
    """

    q = (question or "").lower()
    ocr_hints = (
        "ocr",
        "text",
        "\u6587\u5b57",
        "\u6587\u672c",
        "\u63d0\u53d6",
        "\u8bc6\u522b",
        "read the",
        "extract",
        "transcribe",
    )
    return "<OCR>" if any(hint in q for hint in ocr_hints) else "<DETAILED_CAPTION>"


def analyze(image, question: str | None = None, max_new_tokens: int = 512) -> str:
    if not _ready or _model is None or _processor is None:
        raise RuntimeError(_load_error or "Model is not ready")

    import torch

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


def decode_image(value: str):
    """Decode a base64 string or data URI into an RGB PIL image."""

    from PIL import Image

    if not value:
        raise ValueError("No image data")
    if value.startswith("data:"):
        _, _, value = value.partition(",")
    import base64

    return Image.open(io.BytesIO(base64.b64decode(value))).convert("RGB")
