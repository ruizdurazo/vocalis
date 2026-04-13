#!/usr/bin/env python3
"""
OmniVoice FastAPI server for Vocalis.

Returns raw PCM16 mono at 24 kHz for streaming playback in the macOS app.
"""

from __future__ import annotations

import argparse
import sys
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Literal

import numpy as np
import torch
from fastapi import FastAPI, HTTPException
from fastapi.responses import Response
from pydantic import BaseModel, Field

SAMPLE_RATE = 24_000
VOICES_DIR = Path(__file__).resolve().parent / "voices"
DEFAULT_VOICE_ID = "default"

# Long-form splitting passed to `model.generate` (defaults upstream: 15s / 30s).
# See: https://github.com/k2-fsa/OmniVoice/blob/master/docs/generation-parameters.md
AUDIO_CHUNK_DURATION_SECONDS = 10.0
AUDIO_CHUNK_THRESHOLD_SECONDS = 10.0

tts_model = None


def _pick_dtype(device_map: str, *, mps_float16: bool = False) -> torch.dtype:
    """CUDA uses fp16. MPS defaults to fp32 (fp16 hits Metal bugs like add_dense_scalar_long_long)."""
    if device_map.startswith("cuda"):
        return torch.float16
    if device_map == "mps":
        return torch.float16 if mps_float16 else torch.float32
    return torch.float32


def load_model(
    model_id: str,
    device_map: str,
    dtype: torch.dtype | None = None,
    *,
    attn_implementation: str | None = None,
    mps_float16: bool = False,
) -> None:
    global tts_model
    from omnivoice import OmniVoice

    if dtype is None:
        dtype = _pick_dtype(device_map, mps_float16=mps_float16)

    extra = {}
    if attn_implementation:
        extra["attn_implementation"] = attn_implementation

    print(
        f"Loading OmniVoice ({model_id}) on {device_map} ({dtype})"
        f"{', attn=' + repr(attn_implementation) if attn_implementation else ''}...",
        file=sys.stderr,
    )
    tts_model = OmniVoice.from_pretrained(
        model_id,
        device_map=device_map,
        dtype=dtype,
        **extra,
    )
    print("OmniVoice ready.", file=sys.stderr)


def resolve_clone_paths(voice_id: str) -> tuple[Path, Path | None]:
    """Return (wav_path, txt_path or None)."""
    vid = (voice_id or DEFAULT_VOICE_ID).strip() or DEFAULT_VOICE_ID
    wav = VOICES_DIR / f"{vid}.wav"
    txt = VOICES_DIR / f"{vid}.txt"
    if wav.is_file():
        return wav, txt if txt.is_file() else None

    for w in sorted(VOICES_DIR.glob("*.wav")):
        t = w.with_suffix(".txt")
        if t.is_file():
            return w, t
    raise FileNotFoundError(
        f"No reference WAV in {VOICES_DIR}. Add {vid}.wav (+ optional {vid}.txt)."
    )


def load_reference_wav(path: Path) -> tuple[torch.Tensor, int]:
    """Load reference audio without TorchAudio file I/O (avoids TorchCodec on torchaudio>=2.9)."""
    import soundfile as sf

    data, sr = sf.read(str(path), always_2d=True, dtype="float32")
    # (samples, channels) -> (1, samples)
    if data.ndim != 2 or data.shape[1] < 1:
        raise ValueError(f"Unexpected audio shape from {path}: {getattr(data, 'shape', None)}")
    wav = torch.from_numpy(data.T.copy())
    if wav.shape[0] > 1:
        wav = wav.mean(dim=0, keepdim=True)
    return wav, int(sr)


class SynthesizeBody(BaseModel):
    text: str = Field(..., min_length=1)
    mode: Literal["auto", "design", "clone"] = "auto"
    instruct: str = ""
    voice: str = "default"
    reference_text: str = ""
    language: str = ""
    speed: float = Field(1.0, gt=0.0, le=4.0)
    num_step: int | None = Field(default=None, ge=1, le=128)


@asynccontextmanager
async def lifespan(app: FastAPI):
    VOICES_DIR.mkdir(parents=True, exist_ok=True)
    yield


app = FastAPI(title="Vocalis OmniVoice", lifespan=lifespan)


@app.get("/health")
def health():
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    return {"status": "ok"}


@app.post("/synthesize")
def synthesize(body: SynthesizeBody):
    if tts_model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")

    text = body.text.strip()
    if not text:
        raise HTTPException(status_code=400, detail="No text provided")

    lang = body.language.strip() or None
    gen_kwargs: dict = {
        "audio_chunk_duration": AUDIO_CHUNK_DURATION_SECONDS,
        "audio_chunk_threshold": AUDIO_CHUNK_THRESHOLD_SECONDS,
    }
    if body.num_step is not None:
        gen_kwargs["num_step"] = body.num_step

    try:
        if body.mode == "auto":
            audios = tts_model.generate(
                text=text,
                language=lang,
                speed=body.speed,
                **gen_kwargs,
            )
        elif body.mode == "design":
            ins = body.instruct.strip()
            if not ins:
                raise HTTPException(
                    status_code=400,
                    detail="Voice design mode requires non-empty instruct.",
                )
            audios = tts_model.generate(
                text=text,
                instruct=ins,
                language=lang,
                speed=body.speed,
                **gen_kwargs,
            )
        elif body.mode == "clone":
            wav_path, txt_path = resolve_clone_paths(body.voice)
            ref_text = body.reference_text.strip()
            if not ref_text and txt_path is not None:
                ref_text = txt_path.read_text(encoding="utf-8").strip()
            if not ref_text:
                raise HTTPException(
                    status_code=400,
                    detail="Clone mode needs reference_text or a matching .txt next to the .wav.",
                )
            ref_wav, ref_sr = load_reference_wav(wav_path)
            audios = tts_model.generate(
                text=text,
                ref_audio=(ref_wav, ref_sr),
                ref_text=ref_text,
                language=lang,
                speed=body.speed,
                **gen_kwargs,
            )
        else:
            raise HTTPException(status_code=400, detail="Invalid mode")
    except HTTPException:
        raise
    except Exception as e:
        print(f"Synthesis error: {e}", file=sys.stderr)
        raise HTTPException(status_code=500, detail=str(e)) from e

    if not audios:
        raise HTTPException(status_code=500, detail="Empty generation result")

    wav = audios[0]
    if hasattr(wav, "detach"):
        wav = wav.detach().cpu().float().numpy()
    wav = np.asarray(wav, dtype=np.float32).squeeze()
    wav = np.clip(wav, -1.0, 1.0)
    wav_int16 = (wav * 32767.0).astype(np.int16)

    return Response(
        content=wav_int16.tobytes(),
        media_type="application/octet-stream",
        headers={
            "X-Sample-Rate": str(SAMPLE_RATE),
            "X-Audio-Channels": "1",
            "X-Audio-Format": "pcm16le",
        },
    )


def main():
    parser = argparse.ArgumentParser(description="OmniVoice FastAPI server for Vocalis")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=5055)
    parser.add_argument(
        "--model",
        default="k2-fsa/OmniVoice",
        help="Hugging Face model id or local directory",
    )
    parser.add_argument(
        "--device",
        default="cpu",
        choices=("mps", "cpu", "cuda", "cuda:0"),
        help=(
            "Torch device_map for OmniVoice.from_pretrained. "
            "Default is cpu. For MPS, use a recent omnivoice + PyTorch; the server enables "
            "eager attention by default (see --no-attn-eager)."
        ),
    )
    parser.add_argument(
        "--no-attn-eager",
        action="store_true",
        help=(
            "On MPS, keep Hugging Face default attention (often SDPA). "
            "Faster when it works; on macOS it frequently breaks (bad audio or Metal crashes)."
        ),
    )
    parser.add_argument(
        "--mps-fp16",
        action="store_true",
        help=(
            "On MPS, use float16 (faster, less RAM). Default is float32 on MPS because fp16 often "
            "triggers Metal assertion failures during synthesis."
        ),
    )
    args = parser.parse_args()

    device = args.device
    if device == "mps" and not torch.backends.mps.is_available():
        print("MPS not available; falling back to CPU.", file=sys.stderr)
        device = "cpu"

    if device == "mps":
        print(
            "WARNING: OmniVoice on MPS often hits fatal Metal assertions and exits mid-synthesis. "
            "For reliable use, stop the server and run with --device cpu.",
            file=sys.stderr,
        )

    attn_impl: str | None = None
    if device == "mps" and not args.no_attn_eager:
        attn_impl = "eager"
        print(
            "MPS: using attn_implementation='eager' (avoids broken SDPA / some fused kernels). "
            "Pass --no-attn-eager to disable.",
            file=sys.stderr,
        )

    load_model(
        args.model,
        device_map=device,
        dtype=None,
        attn_implementation=attn_impl,
        mps_float16=args.mps_fp16,
    )

    import uvicorn

    print(f"Starting OmniVoice server on {args.host}:{args.port}", file=sys.stderr)
    uvicorn.run(
        app,
        host=args.host,
        port=args.port,
        log_level="info",
        access_log=False,
    )


if __name__ == "__main__":
    main()
