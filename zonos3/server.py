#!/usr/bin/env python3
"""
ZONOS3-Mini FastAPI server for Vocalis.

Wraps MLX-Audio's lean ZONOS3-Mini checkpoint (`mlx-community/ZONOS3-Mini`),
which pairs the post-training-quantized backbone (4-bit experts, 8-bit mixers)
with the pruned `keep2_plain` 44.1 kHz causal iSTFT decoder and lazy-loaded
MECT-B2 speaker encoder. No PyTorch required.

  GET  /health
  POST /v1/voice/prepare
  POST /v1/audio/speech  (OpenAI-compatible subset, PCM16 streaming)

MLX GPU streams are thread-local. All model load, speaker extraction, and
generate work runs on a single dedicated worker so interrupt/restart cannot
hop threads or overlap generate().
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

import mlx.core as mx
import numpy as np
import uvicorn
from fastapi import FastAPI, HTTPException
from fastapi.responses import Response, StreamingResponse
from mlx_audio.tts.utils import load_model as mlx_load_model
from pydantic import BaseModel, Field

MODEL_ID = "mlx-community/ZONOS3-Mini"
SAMPLE_RATE = 44_100
DEFAULT_MLX_CACHE_LIMIT_MB = 512
DEFAULT_STREAMING_INTERVAL_S = 0.35
DEFAULT_VOICE_ID = "savannah"
CLONE_PREFIX = "clone:"
MIN_SPEED = 0.5
MAX_SPEED = 2.0
# `voices` is a symlink to ../qwen3/voices so engines share reference clips.
VOICES_DIR = Path(__file__).resolve().parent / "voices"

tts_model: Any = None
_sample_rate = SAMPLE_RATE
# Cached 192-d float32 speaker embeddings keyed by clone clip id (e.g. "en", "default").
_cloned_embedding_cache: dict[str, np.ndarray] = {}

# One worker: MLX streams stay on a single thread; generate() never overlaps.
_mlx_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="zonos3-mlx")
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


def configure_mlx_memory(cache_limit_bytes: int) -> None:
    """Cap MLX's Metal buffer pool and log the configured limit."""
    mx.set_cache_limit(int(cache_limit_bytes))
    print(
        f"[Zonos3] MLX cache limit: {cache_limit_bytes / (1024 ** 2):.0f} MiB",
        file=sys.stderr,
    )


def release_mlx_memory() -> None:
    """Return cached MLX buffers to the OS after synthesis or encoder work."""
    gc.collect()
    mx.clear_cache()


def _load_model_on_worker(model_id: str) -> tuple[Any, int]:
    """Load backbone + keep2 codec decoder on the dedicated MLX worker thread."""
    print(f"Loading ZONOS3-Mini ({model_id}) via MLX...", file=sys.stderr)
    model = mlx_load_model(model_id)
    # Eagerly load the keep2_plain decoder so first speech has no extra stall;
    # keep the MECT-B2 speaker encoder unloaded until a clone voice is requested.
    if hasattr(model, "_load_decoder"):
        model._load_decoder()
    sr = getattr(model, "sample_rate", None)
    sample_rate = int(sr) if sr is not None else SAMPLE_RATE
    release_mlx_memory()
    print(
        f"ZONOS3-Mini ready (sample_rate={sample_rate}, voices={len(getattr(model, 'voices', []))}).",
        file=sys.stderr,
    )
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


def resolve_lang_code(language: str | None) -> str:
    """Normalize BCP-47 hint for ZONOS3 text normalization."""
    if not language:
        return "auto"
    raw = language.strip().replace("-", "_").lower()
    return raw or "auto"


def clamp_speed(speed: float | None) -> float:
    if speed is None:
        return 1.0
    return max(MIN_SPEED, min(MAX_SPEED, float(speed)))


def _is_clone_voice(voice_id: str) -> bool:
    return voice_id.startswith(CLONE_PREFIX)


def _clone_clip_id(voice_id: str) -> str:
    clip_id = voice_id[len(CLONE_PREFIX) :].strip()
    return clip_id or "default"


def _resolve_clone_wav_path(clip_id: str) -> Path:
    wav = VOICES_DIR / f"{clip_id}.wav"
    if not wav.is_file():
        raise FileNotFoundError(
            f"Voice reference not found: {wav}. Add {clip_id}.wav under zonos3/voices/ (no transcript required)."
        )
    return wav


def _resolve_voice_on_worker(voice_id: str | None) -> tuple[str | None, np.ndarray | None]:
    """Resolve either a built-in voice name or a cached 192-d cloned speaker embedding.

    Must run on the dedicated MLX worker thread. When extracting a cloned
    speaker embedding, immediately unloads the MECT-B2 speaker encoder afterward
    to keep resident RAM minimal.
    """
    if tts_model is None:
        raise RuntimeError("Model not loaded")

    vid = (voice_id or DEFAULT_VOICE_ID).strip() or DEFAULT_VOICE_ID
    if _is_clone_voice(vid):
        clip_id = _clone_clip_id(vid)
        cached = _cloned_embedding_cache.get(clip_id)
        if cached is not None:
            return None, cached

        wav_path = _resolve_clone_wav_path(clip_id)
        started = time.perf_counter()
        embedding = tts_model.extract_speaker_embedding(str(wav_path))
        emb_np = np.asarray(embedding, dtype=np.float32).reshape(-1)
        _cloned_embedding_cache[clip_id] = emb_np
        # Free MECT-B2 weights and scratch buffers now that the 192-d vector is cached.
        if hasattr(tts_model, "_speaker_encoder"):
            tts_model._speaker_encoder = None
        release_mlx_memory()
        print(
            f"[Zonos3] Cached 192-d speaker embedding for clone:{clip_id} "
            f"in {time.perf_counter() - started:.3f}s (unloaded speaker encoder)",
            file=sys.stderr,
        )
        return None, emb_np

    lower = vid.lower()
    if lower == "none":
        return "none", None

    available = set(getattr(tts_model, "voices", []))
    if available and lower not in available:
        fallback = DEFAULT_VOICE_ID if DEFAULT_VOICE_ID in available else next(iter(sorted(available)))
        print(
            f"[Zonos3] Unknown built-in voice {vid!r}; falling back to {fallback!r}",
            file=sys.stderr,
        )
        return fallback, None
    return lower, None


def synthesize_with_voice(
    text: str,
    voice_id: str | None,
    *,
    language: str | None = None,
    speed: float = 1.0,
):
    if tts_model is None:
        raise RuntimeError("Model not loaded")
    builtin_voice, speaker_embedding = _resolve_voice_on_worker(voice_id)
    lang = resolve_lang_code(language)
    clamped_speed = clamp_speed(speed)
    print(
        f"[Zonos3] synthesize voice={voice_id!r} lang={lang!r} speed={clamped_speed:.2f} chars={len(text)}",
        file=sys.stderr,
    )
    return next(
        tts_model.generate(
            text=text,
            voice=builtin_voice,
            speaker_embedding=speaker_embedding,
            lang_code=lang,
            speed=clamped_speed,
            stream=False,
        )
    )


def synthesize_streaming_with_voice(
    text: str,
    voice_id: str | None,
    *,
    language: str | None = None,
    speed: float = 1.0,
    streaming_interval: float = DEFAULT_STREAMING_INTERVAL_S,
    cancel_event: threading.Event | None = None,
) -> Iterator[np.ndarray]:
    if tts_model is None:
        raise RuntimeError("Model not loaded")
    builtin_voice, speaker_embedding = _resolve_voice_on_worker(voice_id)
    lang = resolve_lang_code(language)
    clamped_speed = clamp_speed(speed)
    print(
        f"[Zonos3] stream voice={voice_id!r} lang={lang!r} speed={clamped_speed:.2f} chars={len(text)}",
        file=sys.stderr,
    )
    for result in tts_model.generate(
        text=text,
        voice=builtin_voice,
        speaker_embedding=speaker_embedding,
        lang_code=lang,
        speed=clamped_speed,
        stream=True,
        streaming_interval=float(streaming_interval),
    ):
        if cancel_event is not None and cancel_event.is_set():
            print("[Zonos3] Stream cancelled / superseded", file=sys.stderr)
            return
        audio = getattr(result, "audio", None)
        if audio is None:
            continue
        pcm = np.array(audio, dtype=np.float32).reshape(-1)
        if pcm.size > 0:
            yield pcm


def _produce_speech_pcm_chunks(
    text: str,
    voice_id: str | None,
    *,
    language: str | None,
    speed: float,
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
            speed=speed,
            streaming_interval=streaming_interval,
            cancel_event=cancel_event,
        ):
            if cancel_event.is_set():
                print("[Zonos3] Stream cancelled / superseded", file=sys.stderr)
                break
            if not ttfb_logged:
                print(
                    f"[Zonos3] Stream TTFB: {time.perf_counter() - started:.3f}s",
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
    voice_id: str | None,
    *,
    language: str | None,
    speed: float,
    streaming_interval: float,
    release_memory: bool = True,
) -> AsyncIterator[bytes]:
    """Async PCM stream backed by the dedicated MLX worker."""
    cancel_event = begin_generation()
    loop = asyncio.get_running_loop()
    queue: asyncio.Queue = asyncio.Queue(maxsize=8)
    future = _mlx_executor.submit(
        _produce_speech_pcm_chunks,
        text,
        voice_id,
        language=language,
        speed=speed,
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
        # Drain any buffered items so a worker blocked on queue.put() can unblock and exit.
        while not queue.empty():
            try:
                queue.get_nowait()
            except asyncio.QueueEmpty:
                break
        try:
            await asyncio.wrap_future(future)
        except Exception as exc:
            print(f"[Zonos3] MLX worker cleanup: {exc}", file=sys.stderr)


def _run_nonstream_synthesis(
    text: str,
    voice_id: str | None,
    *,
    language: str | None,
    speed: float,
    release_memory: bool,
    cancel_event: threading.Event,
):
    try:
        if cancel_event.is_set():
            raise RuntimeError("Synthesis cancelled")
        return synthesize_with_voice(text, voice_id, language=language, speed=speed)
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
    speed: float | None = 1.0
    response_format: Literal["wav", "pcm"] = "pcm"
    stream: bool = True
    streaming_interval: float | None = DEFAULT_STREAMING_INTERVAL_S
    release_memory: bool = True


@asynccontextmanager
async def lifespan(_app: FastAPI):
    try:
        yield
    finally:
        _mlx_executor.shutdown(wait=False, cancel_futures=True)


app = FastAPI(title="Vocalis ZONOS3-Mini", lifespan=lifespan)


@app.get("/health")
def health():
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    return {
        "status": "ok",
        "sample_rate": _sample_rate,
        "model": MODEL_ID,
    }


@app.get("/")
def root():
    return {"status": "ok" if tts_model is not None else "loading"}


@app.post("/v1/voice/prepare")
async def prepare_voice(body: PrepareVoiceRequest):
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    voice_id = body.voice or DEFAULT_VOICE_ID
    try:
        await asyncio.get_running_loop().run_in_executor(
            _mlx_executor,
            lambda: _resolve_voice_on_worker(voice_id),
        )
    except Exception as exc:
        print(f"[Zonos3] Voice prepare error: {exc}", file=sys.stderr)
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
    speed = clamp_speed(body.speed)
    streaming_interval = (
        body.streaming_interval
        if body.streaming_interval is not None
        else DEFAULT_STREAMING_INTERVAL_S
    )

    if body.stream:
        if _is_clone_voice(voice_id):
            clip_id = _clone_clip_id(voice_id)
            if clip_id not in _cloned_embedding_cache:
                try:
                    _resolve_clone_wav_path(clip_id)
                except Exception as exc:
                    print(f"[Zonos3] Synthesis error: {exc}", file=sys.stderr)
                    raise HTTPException(status_code=500, detail=str(exc)) from exc

        return StreamingResponse(
            _stream_speech_pcm_bytes(
                text,
                voice_id,
                language=body.language,
                speed=speed,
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
                speed=speed,
                release_memory=body.release_memory,
                cancel_event=cancel_event,
            ),
        )
    except Exception as exc:
        print(f"[Zonos3] Synthesis error: {exc}", file=sys.stderr)
        raise HTTPException(status_code=500, detail=str(exc)) from exc

    if result is None:
        raise HTTPException(status_code=500, detail="Empty generation result")

    audio_np = np.array(result.audio, dtype=np.float32)
    sample_rate = int(getattr(result, "sample_rate", None) or _sample_rate)

    if body.response_format == "pcm":
        return Response(
            content=float32_pcm_to_bytes(audio_np),
            media_type="audio/L16",
            headers={
                "X-Sample-Rate": str(sample_rate),
                "Content-Disposition": "attachment; filename=speech.pcm",
            },
        )

    wav_bytes = float32_to_wav_bytes(audio_np, sample_rate)
    return Response(
        content=wav_bytes,
        media_type="audio/wav",
        headers={"Content-Disposition": "attachment; filename=speech.wav"},
    )


def main():
    parser = argparse.ArgumentParser(description="ZONOS3-Mini FastAPI server for Vocalis")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8100)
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

    uvicorn.run(app, host=args.host, port=args.port, log_level="warning")


if __name__ == "__main__":
    main()
