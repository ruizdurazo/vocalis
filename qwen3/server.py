#!/usr/bin/env python3
"""
Qwen3-TTS 0.6B Base FastAPI server for Vocalis.

Wraps MLX-Audio's Qwen3-TTS Base model (voice clone) with a Vocalis-friendly API:
  GET  /health
  POST /v1/voice/prepare
  POST /v1/audio/speech  (OpenAI-compatible subset)

MLX GPU streams are thread-local. All model load + generate work runs on a single
dedicated worker so interrupt/restart cannot hop threads or overlap generate().
"""

from __future__ import annotations

import argparse
import asyncio
import gc
import io
import sys
import threading
import time
import wave
from collections.abc import AsyncIterator, Iterator
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Literal

import numpy as np
from fastapi import FastAPI, HTTPException
from fastapi.responses import Response, StreamingResponse
from pydantic import BaseModel, Field

MODEL_ID = "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit"
SAMPLE_RATE = 24_000
DEFAULT_MLX_CACHE_LIMIT_MB = 1024
DEFAULT_STREAMING_INTERVAL_S = 0.32
VOICES_DIR = Path(__file__).resolve().parent / "voices"
DEFAULT_VOICE_ID = "default"
DEFAULT_LANGUAGE = "auto"

# BCP-47 / NLLanguageRecognizer codes → Qwen3-TTS language names.
_LANGUAGE_MAP: dict[str, str] = {
    "en": "English",
    "zh": "Chinese",
    "zh-hans": "Chinese",
    "zh-hant": "Chinese",
    "ja": "Japanese",
    "ko": "Korean",
    "de": "German",
    "fr": "French",
    "ru": "Russian",
    "pt": "Portuguese",
    "es": "Spanish",
    "it": "Italian",
}

tts_model = None
_sample_rate = SAMPLE_RATE
# Resolved (wav_path, ref_text) per voice.
_voice_profile_cache: dict[str, tuple[Path, str]] = {}

# One worker: MLX streams stay on a single thread; generate() never overlaps.
_mlx_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="qwen3-mlx")
_generation_lock = threading.Lock()
_active_cancel_event: threading.Event | None = None


def begin_generation() -> threading.Event:
    """Start a new synthesis generation; cancel any in-flight one at next chunk."""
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
    """Cap MLX's Metal buffer pool and log the configured limit."""
    import mlx.core as mx

    mx.set_cache_limit(int(cache_limit_bytes))
    print(
        f"[Qwen3] MLX cache limit: {cache_limit_bytes / (1024 ** 2):.0f} MiB",
        file=sys.stderr,
    )


def release_mlx_memory() -> None:
    """Return cached MLX buffers to the OS after a synthesis request."""
    import mlx.core as mx

    gc.collect()
    mx.clear_cache()


def _load_model_on_worker(model_id: str) -> tuple[Any, int]:
    """Load the model on the dedicated MLX thread (stream affinity)."""
    _patch_mlx_lm_tokenizer_register()
    from mlx_audio.tts.utils import load_model as mlx_load_model

    print(f"Loading Qwen3-TTS ({model_id}) via MLX...", file=sys.stderr)
    model = mlx_load_model(model_id)
    sr = getattr(model, "sample_rate", None)
    sample_rate = int(sr) if sr is not None else SAMPLE_RATE
    print(f"Qwen3-TTS ready (sample_rate={sample_rate}).", file=sys.stderr)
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


def resolve_qwen_language(language: str | None) -> str:
    """Map BCP-47 / NL codes to mlx-audio `lang_code` (e.g. English, Chinese, auto)."""
    if not language:
        return DEFAULT_LANGUAGE
    raw = language.strip()
    if not raw:
        return DEFAULT_LANGUAGE
    if raw.lower() == "auto":
        return "auto"
    # Already a Qwen / mlx-audio language name.
    if raw.lower() in {v.lower() for v in _LANGUAGE_MAP.values()}:
        for name in _LANGUAGE_MAP.values():
            if name.lower() == raw.lower():
                return name
    base = raw.split("-", 1)[0].lower()
    # Unknown codes → auto (do not force English).
    return _LANGUAGE_MAP.get(raw.lower(), _LANGUAGE_MAP.get(base, "auto"))


def resolve_reference_paths(voice_id: str) -> tuple[Path, str]:
    """Return (wav_path, ref_text) for a bundled clone voice."""
    vid = (voice_id or DEFAULT_VOICE_ID).strip() or DEFAULT_VOICE_ID
    wav = VOICES_DIR / f"{vid}.wav"
    txt = VOICES_DIR / f"{vid}.txt"
    if not wav.is_file():
        raise FileNotFoundError(
            f"Voice reference not found: {wav}. Add {vid}.wav (+ optional {vid}.txt) under qwen3/voices/."
        )
    ref_text = txt.read_text(encoding="utf-8").strip() if txt.is_file() else ""
    if not ref_text:
        raise FileNotFoundError(
            f"Voice reference transcript missing: {txt}. Qwen3 Base cloning needs ref_text."
        )
    return wav, ref_text


def get_voice_profile(voice_id: str) -> tuple[Path, str]:
    vid = (voice_id or DEFAULT_VOICE_ID).strip() or DEFAULT_VOICE_ID
    if vid not in _voice_profile_cache:
        _voice_profile_cache[vid] = resolve_reference_paths(vid)
    return _voice_profile_cache[vid]


def prepare_voice_profile(voice_id: str) -> None:
    get_voice_profile(voice_id)


def synthesize_with_voice(
    text: str,
    voice_id: str,
    *,
    language: str | None = None,
):
    if tts_model is None:
        raise RuntimeError("Model not loaded")
    wav_path, ref_text = get_voice_profile(voice_id)
    lang = resolve_qwen_language(language)
    print(f"[Qwen3] synthesize lang_code={lang!r} (request language={language!r})", file=sys.stderr)
    return next(
        tts_model.generate(
            text=text,
            ref_audio=str(wav_path),
            ref_text=ref_text,
            lang_code=lang,
            stream=False,
        )
    )


def synthesize_streaming_with_voice(
    text: str,
    voice_id: str,
    *,
    language: str | None = None,
    streaming_interval: float = DEFAULT_STREAMING_INTERVAL_S,
    cancel_event: threading.Event | None = None,
) -> Iterator[np.ndarray]:
    if tts_model is None:
        raise RuntimeError("Model not loaded")
    wav_path, ref_text = get_voice_profile(voice_id)
    lang = resolve_qwen_language(language)
    print(f"[Qwen3] stream lang_code={lang!r} (request language={language!r})", file=sys.stderr)
    for result in tts_model.generate(
        text=text,
        ref_audio=str(wav_path),
        ref_text=ref_text,
        lang_code=lang,
        stream=True,
        streaming_interval=float(streaming_interval),
    ):
        if cancel_event is not None and cancel_event.is_set():
            print("[Qwen3] Stream cancelled / superseded", file=sys.stderr)
            return
        audio = getattr(result, "audio", None)
        if audio is None:
            continue
        pcm = np.array(audio, dtype=np.float32).reshape(-1)
        if pcm.size > 0:
            yield pcm


def _produce_speech_pcm_chunks(
    text: str,
    voice_id: str,
    *,
    language: str | None,
    streaming_interval: float,
    release_memory: bool,
    cancel_event: threading.Event,
    loop: asyncio.AbstractEventLoop,
    queue: asyncio.Queue,
) -> None:
    """Run on the MLX worker: push PCM chunks (or error/done) onto an asyncio queue."""
    ttfb_logged = False
    started = time.perf_counter()
    try:
        if cancel_event.is_set():
            return
        for pcm_chunk in synthesize_streaming_with_voice(
            text,
            voice_id,
            language=language,
            streaming_interval=streaming_interval,
            cancel_event=cancel_event,
        ):
            if cancel_event.is_set():
                print("[Qwen3] Stream cancelled / superseded", file=sys.stderr)
                break
            if not ttfb_logged:
                print(
                    f"[Qwen3] Stream TTFB: {time.perf_counter() - started:.3f}s",
                    file=sys.stderr,
                )
                ttfb_logged = True
            item: tuple[str, Any] = ("chunk", float32_pcm_to_bytes(pcm_chunk))
            asyncio.run_coroutine_threadsafe(queue.put(item), loop).result()
    except Exception as exc:
        asyncio.run_coroutine_threadsafe(queue.put(("error", exc)), loop).result()
    finally:
        if release_memory:
            release_mlx_memory()
        asyncio.run_coroutine_threadsafe(queue.put(("done", None)), loop).result()


async def _stream_speech_pcm_bytes(
    text: str,
    voice_id: str,
    *,
    language: str | None,
    streaming_interval: float,
    release_memory: bool = True,
) -> AsyncIterator[bytes]:
    """Async PCM stream backed by the dedicated MLX worker (no Starlette threadpool hops)."""
    cancel_event = begin_generation()
    loop = asyncio.get_running_loop()
    queue: asyncio.Queue = asyncio.Queue(maxsize=8)
    future = _mlx_executor.submit(
        _produce_speech_pcm_chunks,
        text,
        voice_id,
        language=language,
        streaming_interval=streaming_interval,
        release_memory=release_memory,
        cancel_event=cancel_event,
        loop=loop,
        queue=queue,
    )
    try:
        while True:
            kind, payload = await queue.get()
            if kind == "done":
                break
            if kind == "error":
                raise payload
            yield payload
    except (asyncio.CancelledError, GeneratorExit):
        cancel_event.set()
        raise
    finally:
        cancel_event.set()
        try:
            await asyncio.wrap_future(future)
        except Exception as exc:
            print(f"[Qwen3] MLX worker cleanup: {exc}", file=sys.stderr)


def _run_nonstream_synthesis(
    text: str,
    voice_id: str,
    *,
    language: str | None,
    release_memory: bool,
    cancel_event: threading.Event,
):
    try:
        if cancel_event.is_set():
            raise RuntimeError("Synthesis cancelled")
        return synthesize_with_voice(text, voice_id, language=language)
    finally:
        if release_memory:
            release_mlx_memory()


class PrepareVoiceRequest(BaseModel):
    voice: str = DEFAULT_VOICE_ID


class SpeechRequest(BaseModel):
    model: str = Field(default=MODEL_ID)
    input: str
    voice: str | None = DEFAULT_VOICE_ID
    language: str | None = None
    response_format: Literal["wav", "pcm"] = "wav"
    stream: bool = False
    streaming_interval: float | None = DEFAULT_STREAMING_INTERVAL_S
    release_memory: bool = True


@asynccontextmanager
async def lifespan(_app: FastAPI):
    try:
        yield
    finally:
        _mlx_executor.shutdown(wait=False, cancel_futures=True)


app = FastAPI(title="Vocalis Qwen3-TTS", lifespan=lifespan)


@app.get("/health")
def health():
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    return {"status": "ok", "sample_rate": _sample_rate}


@app.get("/")
def root():
    return {"status": "ok" if tts_model is not None else "loading"}


@app.post("/v1/voice/prepare")
def prepare_voice(body: PrepareVoiceRequest):
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    try:
        prepare_voice_profile(body.voice or DEFAULT_VOICE_ID)
    except Exception as exc:
        print(f"Voice prepare error: {exc}", file=sys.stderr)
        raise HTTPException(status_code=500, detail=str(exc)) from exc
    return {"status": "ok", "voice": body.voice or DEFAULT_VOICE_ID}


@app.post("/v1/audio/speech")
async def speech(body: SpeechRequest):
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")

    text = body.input.strip()
    if not text:
        raise HTTPException(status_code=400, detail="No input text provided")

    voice_id = body.voice or DEFAULT_VOICE_ID
    streaming_interval = (
        body.streaming_interval
        if body.streaming_interval is not None
        else DEFAULT_STREAMING_INTERVAL_S
    )

    if body.stream:
        try:
            get_voice_profile(voice_id)
        except Exception as exc:
            print(f"Synthesis error: {exc}", file=sys.stderr)
            raise HTTPException(status_code=500, detail=str(exc)) from exc

        return StreamingResponse(
            _stream_speech_pcm_bytes(
                text,
                voice_id,
                language=body.language,
                streaming_interval=float(streaming_interval),
                release_memory=body.release_memory,
            ),
            media_type="audio/L16",
            headers={
                "X-Sample-Rate": str(_sample_rate),
                "Content-Disposition": "attachment; filename=speech.pcm",
            },
        )

    cancel_event = begin_generation()
    try:
        result = await asyncio.get_running_loop().run_in_executor(
            _mlx_executor,
            lambda: _run_nonstream_synthesis(
                text,
                voice_id,
                language=body.language,
                release_memory=body.release_memory,
                cancel_event=cancel_event,
            ),
        )
    except Exception as exc:
        print(f"Synthesis error: {exc}", file=sys.stderr)
        raise HTTPException(status_code=500, detail=str(exc)) from exc

    if result is None:
        raise HTTPException(status_code=500, detail="Empty generation result")

    audio_np = np.array(result.audio, dtype=np.float32)
    sample_rate = int(getattr(result, "sample_rate", None) or _sample_rate)
    wav_bytes = float32_to_wav_bytes(audio_np, sample_rate)

    return Response(
        content=wav_bytes,
        media_type="audio/wav",
        headers={"Content-Disposition": "attachment; filename=speech.wav"},
    )


def main():
    parser = argparse.ArgumentParser(description="Qwen3-TTS FastAPI server for Vocalis")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8080)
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

    configure_mlx_memory(max(64, args.mlx_cache_limit_mb) * 1024 * 1024)
    load_model(args.model)

    import uvicorn

    uvicorn.run(app, host=args.host, port=args.port, log_level="warning")


if __name__ == "__main__":
    main()
