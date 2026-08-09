# Vocalis

Vocalis is a macOS menu bar app that reads aloud the text you have selected.

You can use the built-in **macOS** voice, a local **[OmniVoice](https://github.com/k2-fsa/OmniVoice)** server (PyTorch), a local **[Supertonic 3](https://huggingface.co/Supertone/supertonic-3)** server (ONNX via the official [`supertonic serve`](https://supertone-inc.github.io/supertonic-py/cli/serve/) CLI), or a local **[Qwen3-TTS](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-Base)** server (MLX via [MLX-Audio](https://github.com/Blaizzy/mlx-audio)).

## Requirements

- **macOS** with Xcode (open `vocalis.xcodeproj` and run the **vocalis** target).
- **Accessibility** permission so the app can read the focused control’s selection (and, when needed, drive copy). On first launch, macOS should prompt you; you can also enable **Vocalis** under **System Settings → Privacy & Security → Accessibility**.
- **OmniVoice (optional):** Python **3.11+** and **[uv](https://github.com/astral-sh/uv)** are recommended. The first time the model loads, downloads can take a long time.
- **Supertonic 3 (optional):** Same Python **3.11+** and **uv**; run `uv sync` in `supertonic/`. The first run downloads ONNX weights from Hugging Face (can take several minutes).
- **Qwen3-TTS (optional, Apple Silicon):** Python **3.11+** and **uv**; run `uv sync` in `qwen3/`. Requires an M-series Mac (MLX). Uses the 0.6B Base clone model (`mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit`). Apache-2.0.

### Swift dependency

The app depends on **[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts)** (Swift Package Manager). Xcode resolves it from the project file.

## Setup

1. Clone the repository and open `**vocalis.xcodeproj`\*\* in Xcode.
2. **Build and run** the Vocalis scheme. The app shows a **“V”** item in the menu bar.
3. Grant **Accessibility** if prompted (see above).

### Using OmniVoice

1. In a terminal, from the repo root:

```bash
 cd omnivoice
 uv sync
```

2. For **clone** mode, add reference audio under `**omnivoice/voices/`\*\* (e.g. `default.wav` and optionally `default.txt`). The server and Settings UI describe voice IDs relative to those files.
3. In **Settings → Speech Engine**, choose **OmniVoice (Local)**. When you speak text, the app runs `uv run` on `**omnivoice/server.py`** (or `python3` if `uv` is missing), picks a free port starting at **5055**, waits for `**/health`**, then streams PCM from `**/synthesize**` and plays it with **AVAudioEngine**.

If the server script cannot be found, ensure you run the app from a layout where `**omnivoice/server.py`\*\* exists (typical dev tree next to the Xcode project), or bundle/copy the server as your distribution workflow requires.

### Using Supertonic 3

1. In a terminal, from the repo root:
   ```bash
   cd supertonic
   uv sync
   ```
2. In **Settings → Speech Engine**, choose **Supertonic 3 (Local)**. When you speak text, the app runs `**uv run supertonic serve**` from the `**supertonic/`** directory (or `.venv/bin/supertonic` / a `supertonic` on `PATH` if `uv` is missing), binds a free port starting at **6060**, waits until **`GET /v1/health`** returns **200**, then calls **`POST /v1/tts`** for each text chunk. Responses are **WAV (PCM16)** at the model sample rate (typically **44.1 kHz**); Vocalis decodes them and plays with **AVAudioEngine\*\*.

If the `supertonic` project cannot be found, run the app from a dev tree where `**supertonic/pyproject.toml`\*\* sits next to the Xcode project (same resolution rules as OmniVoice), or adjust your distribution bundle to include that folder.

### Using Qwen3-TTS

1. In a terminal, from the repo root:
   ```bash
   cd qwen3
   uv sync
   ```
2. In **Settings → Speech Engine**, choose **Qwen3-TTS (Local)** (Apple Silicon only). When you speak text, the app runs `**uv run server.py**` from the `**qwen3/`** directory, binds a free port starting at **8080**, waits until **`GET /health`** returns **200** (after the model finishes loading), then calls **`POST /v1/audio/speech`** with **`stream: true`** and **`response_format: "pcm"`**. Audio is raw **PCM16** (header `X-Sample-Rate`, typically **24 kHz**); Vocalis plays it with **AVAudioEngine\*\*.

The server preloads **`mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit`** at startup. First launch downloads weights from Hugging Face.

**Voice cloning:** **Default** clones from `qwen3/voices/default.wav` (+ `default.txt` transcript). Replace those files (or add another `qwen3/voices/<id>.wav` + `.txt` and select it once the Settings picker is extended) to change the speaker. Use **Language** in Settings to force Qwen’s `lang_code` (`Auto` uses system language detection). Speech Speed is not applied for this engine yet.

If the `qwen3` project cannot be found, run the app from a dev tree where `**qwen3/pyproject.toml`\*\* sits next to the Xcode project (same resolution rules as OmniVoice and Supertonic).

> **Note:** `Utils.sanitizeForSpeech` strips angle-bracket markup (including HTML). If you rely on Supertonic **expression tags** (e.g. `<laugh>`), they may be removed before synthesis unless you adjust the pipeline later.

#### OmniVoice on Apple Silicon (CPU vs MPS)

**Use CPU for reliable OmniVoice in Vocalis.** PyTorch’s MPS backend still hits **fatal Metal assertions** during synthesis on many setups (for example `validateComputeFunctionArguments` / `add_dense_scalar_long_long`), which kills the server and shows as “network connection lost” in the app. That can happen even with **float32** and **eager attention**—it is not something Vocalis can patch; it needs fixes in **PyTorch / Apple’s Metal stack** (and possibly OmniVoice) over time.

The **Use GPU (Metal / MPS)** option remains **experimental** for people who want to retry after upgrades. If you enable it, `server.py` defaults to float32 on MPS and eager attention; optional **float16** is faster when it does not crash.

For **GPU-class latency** with this model family, a **Linux/Windows box with NVIDIA CUDA** (or a remote inference service) is the realistic path—not Apple GPU via current PyTorch MPS for this workload.

## How it works

### Triggering speech

- **Menu bar:** Click **V** → **Speak Selected Text**.
- **Global shortcut:** Default **⌘⌥S** (Command–Option–S), configurable in **Settings**. The shortcut is debounced slightly so a single key-up sequence does not stop and restart speech.

If there is **no selection**, triggering **Speak** again **stops** playback when something is already speaking (same as an intentional stop).

### Getting the selected text

`**TextCaptureManager`\*\* tries, in order:

1. **Accessibility API** — reads `kAXSelectedTextAttribute` from the focused UI element in the focused app. This avoids touching the clipboard.
2. **Clipboard fallback** — simulates **⌘C** and reads the general pasteboard if accessibility does not return text (common in some Electron or custom UI apps).

### From selection to audio

`**SpeechManager`\*\* runs a short pipeline before any engine speaks:

1. **Trim** whitespace.
2. For **OmniVoice**, **Supertonic**, and **Qwen3**, **Markdown / newline** helpers (`Utils.omniVoicePauseMarkersForNewlines`, `Utils.omniVoiceNormalizeMarkdownForSpeech`) run on the trimmed text before sanitize.
3. **Sanitize** with `**Utils.sanitizeForSpeech`\*\* (strip HTML-like tags and comments, decode common entities, normalize whitespace) so pasted markup does not get read aloud literally.
4. **Pronunciation** substitutions from `**PronunciationManager**`.
5. **Language hint** via `**NLLanguageRecognizer`** (`Utils.detectLanguage`) for the native engine, as a hint for OmniVoice unless you set a language override, and mapped to Supertonic language codes (or `na`) unless you set **Language override\*\* in Supertonic settings.

The active engine implements `**SpeechEngine**`: `speak(text:language:)` and `stop()`.

### Speech engines

| Engine                   | Role                                                                                                                                                                                           |
| ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Native (macOS)**       | `**AVSpeechSynthesizer`\*\*; full system voices, per-language preferred voices, rate mapping in Settings.                                                                                      |
| **OmniVoice (Local)**    | FastAPI + PyTorch; modes (auto / voice design / clone), voice ID, optional instruct and reference text, speed, optional diffusion steps. Server lifecycle is owned by `**OmniVoiceEngine`\*\*. |
| **Supertonic 3 (Local)** | Official `supertonic serve` + ONNX Runtime; preset voices (M1–M5, F1–F5), `lang`, `speed`, `steps`. Server lifecycle is owned by `**SupertonicEngine`\*\*.                                     |
| **Qwen3-TTS (Local)**    | MLX-Audio + `Qwen3-TTS-12Hz-0.6B-Base` (8-bit); reference voice cloning on Apple Silicon. Server lifecycle is owned by `**Qwen3Engine`\*\*.                                                    |

In code, `**TTSEngineType**` defines **Native**, **OmniVoice**, **Supertonic**, and **Qwen3** (Qwen3 is listed only on Apple Silicon).

### Settings

**Settings** (menu bar → **Settings…** or **⌘,**) includes the global shortcut recorder, speech speed, engine choice, engine-specific options (OmniVoice and Supertonic), native voice pickers / per-language preferences, and pronunciation rules where implemented. The selected engine is persisted across launches.

## Project layout (high level)

| Path                               | Purpose                                                                                                |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `vocalis/App.swift`                | App entry, menu bar, hotkey registration, settings window hosting.                                     |
| `vocalis/SpeechManager.swift`      | Engine selection, pipeline, persistence (engine, rate, native / OmniVoice / Supertonic / Qwen3 prefs). |
| `vocalis/TextCaptureManager.swift` | Selection via accessibility + clipboard fallback.                                                      |
| `vocalis/SpeechEngine.swift`       | `TTSEngineType` and `SpeechEngine` protocol.                                                           |
| `vocalis/*Engine.swift`            | `NativeSpeechEngine`, `OmniVoiceEngine`, `SupertonicEngine`, `Qwen3Engine`.                            |
| `vocalis/SettingsView.swift`       | SwiftUI settings UI.                                                                                   |
| `omnivoice/`                       | Python project (`pyproject.toml`, `server.py`, `voices/`) for OmniVoice.                               |
| `supertonic/`                      | Python project (`pyproject.toml`, `uv.lock`) wrapping `supertonic[serve]`.                             |
| `qwen3/`                           | Python project (`pyproject.toml`, `server.py`, `uv.lock`) for Qwen3-TTS 0.6B Base via MLX-Audio.       |

---

**Summary:** Build and run from Xcode, grant Accessibility, optionally `uv sync` in `**omnivoice/`**, `**supertonic/`**, `**qwen3/`** for local neural TTS. Select text anywhere, press the shortcut or use the menu, and Vocalis sanitizes and speaks it with your chosen engine.
