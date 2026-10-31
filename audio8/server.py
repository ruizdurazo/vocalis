#!/usr/bin/env python3
"""
Audio8-TTS Realistic 0.6B FastAPI server for Vocalis.

Wraps the MLX-Audio build of Edge0/Audio8-TTS-Realistic-0.6b
(nativ-community/Audio8-TTS-Realistic-0.6b-8bit). The upstream checkpoint
targets CUDA; this server is the Apple Silicon path and does not use PyTorch.

  GET  /health
  POST /v1/voice/prepare
  POST /v1/audio/speech

Generation returns one complete waveform per call (no token streaming).
MLX GPU streams are thread-local, so load + generate stay on one worker.
"""

from __future__ import annotations

import argparse
import asyncio
import gc
import inspect
import io
import sys
import threading
import time
import wave
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Literal

import numpy as np
from fastapi import FastAPI, HTTPException
from fastapi.responses import Response
from pydantic import BaseModel, Field

MODEL_ID = "nativ-community/Audio8-TTS-Realistic-0.6b-8bit"
SAMPLE_RATE = 44_100
DEFAULT_MLX_CACHE_LIMIT_MB = 1024
DEFAULT_TEMPERATURE = 0.8
DEFAULT_TOP_P = 0.95
DEFAULT_TOP_K = 50
DEFAULT_MAX_TOKENS = 1024
# `voices` is a symlink to ../qwen3/voices so both engines share reference clips.
VOICES_DIR = Path(__file__).resolve().parent / "voices"
DEFAULT_VOICE_ID = "builtin"
BUILTIN_VOICE_ID = "builtin"

tts_model = None
_sample_rate = SAMPLE_RATE
# Resolved (wav_path, ref_text) per clone voice. Built-in voice has no profile.
_voice_profile_cache: dict[str, tuple[Path, str]] = {}

_mlx_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="audio8-mlx")
_generation_lock = threading.Lock()
_active_cancel_event: threading.Event | None = None


def begin_generation() -> threading.Event:
    """Mark a new request. In-flight Audio8 generation cannot be interrupted mid-step."""
    global _active_cancel_event
    with _generation_lock:
        if _active_cancel_event is not None:
            _active_cancel_event.set()
        cancel_event = threading.Event()
        _active_cancel_event = cancel_event
        return cancel_event


def _patch_mlx_lm_tokenizer_register() -> None:
    """mlx_lm registers tokenizer configs as strings; transformers 5.x requires classes."""
    import transformers.models.auto.tokenization_auto as ta
    from transformers import PretrainedConfig

    original = ta.AutoTokenizer.register

    def patched(config_class, *args, **kwargs):
        if isinstance(config_class, str):
            name = config_class

            class _Cfg(PretrainedConfig):
                model_type = name

            config_class = _Cfg
        return original(config_class, *args, **kwargs)

    ta.AutoTokenizer.register = patched


def configure_mlx_memory(cache_limit_bytes: int) -> None:
    import mlx.core as mx

    mx.set_cache_limit(int(cache_limit_bytes))
    print(
        f"[Audio8] MLX cache limit: {cache_limit_bytes / (1024 ** 2):.0f} MiB",
        file=sys.stderr,
    )


def release_mlx_memory() -> None:
    import mlx.core as mx

    gc.collect()
    mx.clear_cache()


def _patch_audio8_quantized_embeddings() -> None:
    """The 8-bit checkpoint stores tied token embeddings as packed uint32.

    mlx-audio multiplies activations by that packed matrix and sizes the KV
    cache from its dtype, which crashes generation. Use the quantized tied
    projection and a floating-point cache instead.
    """
    import mlx.core as mx
    import mlx.nn as nn
    from mlx_audio.tts.models.arktts.arktts import ArkttsModel

    if getattr(ArkttsModel, "_vocalis_quantized_patch", False):
        return

    integer_dtypes = {
        mx.uint8,
        mx.uint16,
        mx.uint32,
        mx.int8,
        mx.int16,
        mx.int32,
        mx.int64,
    }

    def tied_logits(module, normalized):
        embeddings = module.embeddings
        if isinstance(embeddings, nn.QuantizedEmbedding):
            return embeddings.as_linear(normalized)
        return normalized @ embeddings.weight.T

    original_setup = ArkttsModel._setup_generation_caches

    def setup_generation_caches(self, batch_size, dtype):
        if dtype in integer_dtypes:
            dtype = mx.bfloat16
        return original_setup(self, batch_size, dtype)

    def slow_step(self, input_ids, cache_start, cache_positions, position_ids, attention_mask):
        config = self.config
        hidden = self._embed(input_ids)
        if config.uses_falcon_slow:
            normalized = self.slow(hidden, cache=self._slow_cache)[:, -1:]
            return self.semantic_output(normalized)[:, -1], normalized
        rope = self._freqs_cis[position_ids]
        mask = self._causal_mask(attention_mask, cache_positions, config.max_seq_len)
        for layer in self.layers:
            hidden = layer(hidden, rope, mask, cache_start)
        hidden = hidden[:, -1:]
        normalized = self.norm(hidden)
        logits = tied_logits(self, normalized)[:, -1]
        fast_hidden = normalized if config.norm_fastlayer_input else hidden
        return logits, fast_hidden

    ArkttsModel._setup_generation_caches = setup_generation_caches
    ArkttsModel._slow_step = slow_step
    ArkttsModel._vocalis_quantized_patch = True


def _load_model_on_worker(model_id: str) -> tuple[Any, int]:
    _patch_mlx_lm_tokenizer_register()
    _patch_audio8_quantized_embeddings()
    from mlx_audio.tts.utils import load_model as mlx_load_model

    print(f"Loading Audio8-TTS ({model_id}) via MLX...", file=sys.stderr)
    model = mlx_load_model(model_id)
    sr = getattr(model, "sample_rate", None)
    sample_rate = int(sr) if sr is not None else SAMPLE_RATE
    print(f"Audio8-TTS ready (sample_rate={sample_rate}).", file=sys.stderr)
    return model, sample_rate


def load_model(model_id: str) -> None:
    global tts_model, _sample_rate
    tts_model, _sample_rate = _mlx_executor.submit(_load_model_on_worker, model_id).result()


def float32_pcm_to_bytes(audio: np.ndarray) -> bytes:
    pcm = np.clip(np.asarray(audio, dtype=np.float32).squeeze(), -1.0, 1.0)
    return (pcm * 32767.0).astype(np.int16).tobytes()


def float32_to_wav_bytes(audio: np.ndarray, sample_rate: int) -> bytes:
    wav = np.clip(np.asarray(audio, dtype=np.float32).squeeze(), -1.0, 1.0)
    pcm = (wav * 32767.0).astype(np.int16)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm.tobytes())
    return buf.getvalue()


def _is_builtin_voice(voice_id: str | None) -> bool:
    vid = (voice_id or DEFAULT_VOICE_ID).strip() or DEFAULT_VOICE_ID
    return vid == BUILTIN_VOICE_ID


def resolve_reference_paths(voice_id: str) -> tuple[Path, str]:
    vid = (voice_id or DEFAULT_VOICE_ID).strip() or DEFAULT_VOICE_ID
    if _is_builtin_voice(vid):
        raise ValueError("Built-in voice does not use a reference clip.")
    wav = VOICES_DIR / f"{vid}.wav"
    txt = VOICES_DIR / f"{vid}.txt"
    if not wav.is_file():
        raise FileNotFoundError(
            f"Voice reference not found: {wav}. Add {vid}.wav (+ {vid}.txt) under audio8/voices/."
        )
    ref_text = txt.read_text(encoding="utf-8").strip() if txt.is_file() else ""
    if not ref_text:
        raise FileNotFoundError(
            f"Voice reference transcript missing: {txt}. Audio8 cloning needs ref_text."
        )
    return wav, ref_text


def get_voice_profile(voice_id: str) -> tuple[Path, str] | None:
    vid = (voice_id or DEFAULT_VOICE_ID).strip() or DEFAULT_VOICE_ID
    if _is_builtin_voice(vid):
        return None
    if vid not in _voice_profile_cache:
        _voice_profile_cache[vid] = resolve_reference_paths(vid)
    return _voice_profile_cache[vid]


def _generate_call_kwargs(
    text: str,
    voice_id: str,
    *,
    max_tokens: int,
) -> dict[str, Any]:
    if tts_model is None:
        raise RuntimeError("Model not loaded")

    kwargs: dict[str, Any] = {
        "text": text,
        "temperature": DEFAULT_TEMPERATURE,
        "top_p": DEFAULT_TOP_P,
        "top_k": DEFAULT_TOP_K,
        "max_tokens": max_tokens,
    }
    profile = get_voice_profile(voice_id)
    if profile is not None:
        wav_path, ref_text = profile
        kwargs["ref_audio"] = str(wav_path)
        kwargs["ref_text"] = ref_text

    parameters = inspect.signature(tts_model.generate).parameters
    has_var_keyword = any(
        parameter.kind == inspect.Parameter.VAR_KEYWORD for parameter in parameters.values()
    )
    if "max_tokens" not in parameters and not has_var_keyword and "max_new_tokens" in parameters:
        kwargs["max_new_tokens"] = kwargs.pop("max_tokens")

    if has_var_keyword:
        return kwargs

    accepted = {key: value for key, value in kwargs.items() if key in parameters}
    dropped = sorted(set(kwargs) - set(accepted))
    if dropped:
        print(f"[Audio8] Ignoring unsupported generate args: {dropped}", file=sys.stderr)
    if "text" not in accepted:
        raise RuntimeError("Audio8 generate() does not accept a text argument")
    return accepted


def synthesize_with_voice(text: str, voice_id: str, *, max_tokens: int = DEFAULT_MAX_TOKENS):
    if tts_model is None:
        raise RuntimeError("Model not loaded")
    kwargs = _generate_call_kwargs(text, voice_id, max_tokens=max_tokens)
    cloning = "ref_audio" in kwargs
    print(
        f"[Audio8] synthesize voice={voice_id!r} clone={cloning} "
        f"chars={len(text)} max_tokens={kwargs.get('max_tokens', kwargs.get('max_new_tokens'))}",
        file=sys.stderr,
    )
    started = time.perf_counter()
    result = next(tts_model.generate(**kwargs))
    print(f"[Audio8] Synthesis finished in {time.perf_counter() - started:.3f}s", file=sys.stderr)
    return result


def _run_synthesis(
    text: str,
    voice_id: str,
    *,
    max_tokens: int,
    release_memory: bool,
    cancel_event: threading.Event,
):
    try:
        if cancel_event.is_set():
            raise RuntimeError("Synthesis cancelled")
        return synthesize_with_voice(text, voice_id, max_tokens=max_tokens)
    finally:
        if release_memory:
            release_mlx_memory()


class PrepareVoiceRequest(BaseModel):
    voice: str = DEFAULT_VOICE_ID


class SpeechRequest(BaseModel):
    model: str = Field(default=MODEL_ID)
    input: str
    voice: str | None = DEFAULT_VOICE_ID
    response_format: Literal["wav", "pcm"] = "pcm"
    max_tokens: int | None = None
    release_memory: bool = True


@asynccontextmanager
async def lifespan(_app: FastAPI):
    try:
        yield
    finally:
        _mlx_executor.shutdown(wait=False, cancel_futures=True)


app = FastAPI(title="Vocalis Audio8-TTS", lifespan=lifespan)


@app.get("/health")
def health():
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    return {"status": "ok", "sample_rate": _sample_rate, "model": MODEL_ID}


@app.get("/")
def root():
    return {"status": "ok" if tts_model is not None else "loading"}


@app.post("/v1/voice/prepare")
def prepare_voice(body: PrepareVoiceRequest):
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    voice_id = body.voice or DEFAULT_VOICE_ID
    try:
        get_voice_profile(voice_id)
    except Exception as exc:
        print(f"Voice prepare error: {exc}", file=sys.stderr)
        raise HTTPException(status_code=500, detail=str(exc)) from exc
    return {"status": "ok", "voice": voice_id}


@app.post("/v1/audio/speech")
async def speech(body: SpeechRequest):
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")

    text = body.input.strip()
    if not text:
        raise HTTPException(status_code=400, detail="No input text provided")

    voice_id = body.voice or DEFAULT_VOICE_ID
    max_tokens = body.max_tokens if body.max_tokens is not None else DEFAULT_MAX_TOKENS
    if max_tokens <= 0:
        raise HTTPException(status_code=400, detail="max_tokens must be positive")

    cancel_event = begin_generation()
    try:
        result = await asyncio.get_running_loop().run_in_executor(
            _mlx_executor,
            lambda: _run_synthesis(
                text,
                voice_id,
                max_tokens=max_tokens,
                release_memory=body.release_memory,
                cancel_event=cancel_event,
            ),
        )
    except asyncio.CancelledError:
        cancel_event.set()
        raise
    except Exception as exc:
        print(f"Synthesis error: {exc}", file=sys.stderr)
        raise HTTPException(status_code=500, detail=str(exc)) from exc

    if cancel_event.is_set() or result is None:
        return Response(status_code=204)

    audio = getattr(result, "audio", None)
    if audio is None:
        raise HTTPException(status_code=500, detail="Empty generation result")

    audio_np = np.array(audio, dtype=np.float32)
    if audio_np.size == 0:
        raise HTTPException(status_code=500, detail="Empty generation result")

    sample_rate = int(getattr(result, "sample_rate", None) or _sample_rate)
    if body.response_format == "wav":
        return Response(
            content=float32_to_wav_bytes(audio_np, sample_rate),
            media_type="audio/wav",
            headers={"Content-Disposition": "attachment; filename=speech.wav"},
        )

    return Response(
        content=float32_pcm_to_bytes(audio_np),
        media_type="audio/L16",
        headers={
            "X-Sample-Rate": str(sample_rate),
            "Content-Disposition": "attachment; filename=speech.pcm",
        },
    )


def main():
    parser = argparse.ArgumentParser(description="Audio8-TTS FastAPI server for Vocalis")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8090)
    parser.add_argument("--model", default=MODEL_ID)
    parser.add_argument(
        "--mlx-cache-limit-mb",
        type=int,
        default=DEFAULT_MLX_CACHE_LIMIT_MB,
        help=(
            "Cap MLX Metal buffer cache in MiB (default "
            f"{DEFAULT_MLX_CACHE_LIMIT_MB}). Lower to reduce RAM growth."
        ),
    )
    args = parser.parse_args()

    try:
        configure_mlx_memory(max(64, args.mlx_cache_limit_mb) * 1024 * 1024)
        load_model(args.model)
    except Exception as exc:
        print(f"[Audio8] Failed to load model: {exc}", file=sys.stderr)
        raise

    import uvicorn

    uvicorn.run(app, host=args.host, port=args.port, log_level="warning")


if __name__ == "__main__":
    main()
