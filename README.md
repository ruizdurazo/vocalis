# Vocalis

Vocalis is a macOS menu bar app that reads aloud the text you have selected.

You can use the built-in **macOS** voice, a local **[Qwen3-TTS](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-Base)** server (MLX via [MLX-Audio](https://github.com/Blaizzy/mlx-audio)), a local **[Audio8-TTS](https://huggingface.co/Edge0/Audio8-TTS-Realistic-0.6b)** server (MLX via MLX-Audio), or a local **[ZONOS3-Mini](https://huggingface.co/Zyphra/ZONOS3-Mini)** server (MLX via MLX-Audio).

## Requirements

- **macOS** with Xcode (open `vocalis.xcodeproj` and run the **vocalis** target). The app is an agent (`LSUIElement`): it lives in the menu bar and has no Dock icon.
- **Accessibility** permission so the app can read the focused control’s selection (and, when needed, drive copy). On first launch, macOS should prompt you; you can also enable **Vocalis** under **System Settings → Privacy & Security → Accessibility**.
- **Qwen3-TTS (optional, Apple Silicon):** Python **3.11+** and **uv**; run `uv sync` in `qwen3/`. Requires an M-series Mac (MLX). Uses the 0.6B Base clone model (`mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit`). Apache-2.0. 24 kHz streaming.
- **Audio8-TTS (optional, Apple Silicon):** Python **3.11+** and **uv**; run `uv sync` in `audio8/`. Requires an M-series Mac (MLX). Uses the Realistic 0.6B model (`nativ-community/Audio8-TTS-Realistic-0.6b-8bit`, converted from `Edge0/Audio8-TTS-Realistic-0.6b`). Apache-2.0. 44.1 kHz. The upstream checkpoint expects a CUDA GPU; Vocalis runs the MLX build instead.
- **ZONOS3-Mini (optional, Apple Silicon):** Python **3.11+** and **uv**; run `uv sync` in `zonos3/`. Requires an M-series Mac (MLX). Uses the lean PTQ + `keep2_plain` checkpoint (`mlx-community/ZONOS3-Mini`, ~1.4 GB on disk, 100M active / 886M total MoE, 44.1 kHz streaming, 43 languages). Apache-2.0.

### Swift dependency

The app depends on **[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts)** (Swift Package Manager). Xcode resolves it from the project file.

## Setup

1. Clone the repository and open **`vocalis.xcodeproj`** in Xcode.
2. **Build and run** the Vocalis scheme. The app adds its menu bar icon (no Dock icon).
3. Grant **Accessibility** if prompted (see above).

Local servers start only when you speak with that engine. After `uv sync`, Vocalis prefers the project `.venv` Python, then `uv run`, then `python3`. Each server binds `127.0.0.1` on the first free port at or above its default. Switching to another engine stops the previous server. Quitting Vocalis stops every local server.

### Using Qwen3-TTS

1. In a terminal, from the repo root:

   ```bash
   cd qwen3
   uv sync
   ```

2. In **Settings → Speech Engine**, choose **Qwen3-TTS (Local)** (Apple Silicon only). When you speak text, the app starts `qwen3/server.py`, binds a free port starting at **8080**, waits until **`GET /health`** returns **200** (after the model finishes loading), prepares the voice with **`POST /v1/voice/prepare`**, then calls **`POST /v1/audio/speech`** with **`stream: true`** and **`response_format: "pcm"`**. Audio is raw **PCM16** (header `X-Sample-Rate`, **24 kHz**). Long selections are split into chunks of about **240** characters and played in order with **AVAudioEngine**. The server stays up until you switch engines or quit.

The server preloads **`mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit`** at startup. First launch downloads weights from Hugging Face.

**Voice:** **Auto (by language)** clones from `qwen3/voices/<lang>.wav` for en/de/es/fr/it, otherwise `default.wav`. Each clip needs a matching `.txt` transcript. You can also pin **Default**, **English**, **German**, **Spanish**, **French**, or **Italian** in Settings. Replace the files under `qwen3/voices/` to change a speaker.

**Language** forces Qwen’s `lang_code` (`Auto` uses system language detection) and also steers **Auto** voice selection. Choices: Auto, English, Chinese, Japanese, Korean, German, French, Russian, Portuguese, Spanish, Italian. Languages without a dedicated clip fall back to `default`. **Speech Speed** is not applied for this engine.

If the `qwen3` project cannot be found, run the app from a dev tree where `qwen3/pyproject.toml` sits next to the Xcode project.

### Using Audio8-TTS

1. In a terminal, from the repo root:

   ```bash
   cd audio8
   uv sync
   ```

2. In **Settings → Speech Engine**, choose **Audio8-TTS (Local)** (Apple Silicon only). When you speak text, the app starts `audio8/server.py`, binds a free port starting at **8090**, waits until **`GET /health`** returns **200** (after the model finishes loading), prepares a clone voice when needed, then calls **`POST /v1/audio/speech`** with **`response_format: "pcm"`**. Audio is raw **PCM16** (header `X-Sample-Rate`, **44.1 kHz**). Audio8 returns one waveform per request, so Vocalis splits the selection into chunks of about **160** characters and plays them in order with **AVAudioEngine**. The server stays up until you switch engines or quit.

The server preloads **`nativ-community/Audio8-TTS-Realistic-0.6b-8bit`** at startup. First launch downloads weights from Hugging Face.

**Voice:** **Built-in (no reference)** uses the model’s own voice. **Auto (clone by language)** clones from `audio8/voices/<lang>.wav` for en/de/es/fr/it, otherwise `default`. Those files are the shared `qwen3/voices` clips, and the reference transcript must match the clip. You can also pin **Default** or a single language. Audio8 infers language from the text (23 languages). **Speech Speed** is not applied for this engine.

If the `audio8` project cannot be found, run the app from a dev tree where `audio8/pyproject.toml` sits next to the Xcode project.

### Using ZONOS3-Mini

1. In a terminal, from the repo root:

   ```bash
   cd zonos3
   uv sync
   ```

2. In **Settings → Speech Engine**, choose **ZONOS3-Mini (Local)** (Apple Silicon only). When you speak text, the app starts `zonos3/server.py`, binds a free port starting at **8100**, waits until **`GET /health`** returns **200**, prepares the voice, then calls **`POST /v1/audio/speech`** with **`stream: true`** and **`response_format: "pcm"`**. Audio is streamed raw **PCM16** at **44.1 kHz**. Selections are split into chunks of about **400** characters and played in order with **AVAudioEngine**.

The server preloads **`mlx-community/ZONOS3-Mini`** (4-bit experts / 8-bit mixers PTQ backbone + pruned `keep2_plain` decoder) with a 512 MiB MLX cache cap. It shuts down after **10 minutes** of inactivity, and also when you switch engines or quit.

**Voice:** **Auto (built-in by language)** maps detected languages to bundled speaker presets (English → Savannah, German → Liesel, Spanish → Ximena, French → Gaspard, Italian → Ginevra, Portuguese → Leonor, Chinese → Meilin, Korean → Seoyeon, Hindi → Ananya; other languages use Savannah) without loading the speaker encoder. Settings also lists the other bundled presets (Wyatt, Imogen, Rupert, Jett, Wolfgang, Rodrigo, Lorenzo, Thiago, Haoran, Minjun, Arjun). **Auto (clone by language)** and the **Clone:** entries use `zonos3/voices/<id>.wav` (symlinked to `qwen3/voices`, no `.txt` transcript required), cache the 192-d embedding, and unload the speaker encoder afterward.

**Speech Speed** in Settings maps to ZONOS3-Mini’s speaking-rate control (clamped to **0.5×–2.0×**).

If the `zonos3` project cannot be found, run the app from a dev tree where `zonos3/pyproject.toml` sits next to the Xcode project.

## How it works

### Triggering speech

- **Menu bar:** Click the Vocalis icon → **Speak Selected Text**.
- **Global shortcut:** Default **⌘⌥S** (Command–Option–S), configurable in **Settings**. The shortcut is debounced (about 0.35s) so a single key-up sequence does not stop and restart speech.

If there is **no selection**, triggering **Speak** again **stops** playback when something is already speaking.

### Getting the selected text

**`TextCaptureManager`** tries, in order:

1. **Accessibility API** — reads `kAXSelectedTextAttribute` from the focused UI element in the focused app. This avoids touching the clipboard.
2. **Clipboard fallback** — simulates **⌘C** and reads the general pasteboard if accessibility does not return text (common in some Electron or custom UI apps). This replaces the clipboard contents.

### From selection to audio

**`SpeechManager`** runs a short pipeline before any engine speaks:

1. **Trim** whitespace.
2. **Strip Markdown blockquotes** (`Utils.stripLeadingGreaterThan`) so a leading `>` is not spoken.
3. For **Qwen3**, **Audio8**, and **ZONOS3-Mini**, `Utils.prepareTextForLocalEngines` turns newlines into a pause and strips Markdown `*` / `_` before sanitize.
4. **Sanitize** with **`Utils.sanitizeForSpeech`** (strip HTML-like tags and comments, decode common entities, normalize whitespace) so pasted markup does not get read aloud literally. A leftover leading `>` is stripped again.
5. **Pronunciation** substitutions from **`PronunciationManager`** (longest match first; case-insensitive by default).
6. **Language hint** via `NLLanguageRecognizer` (`Utils.detectLanguage`) for the native engine, for Qwen3’s `lang_code` unless you set a language override, for Audio8 voice routing, and for ZONOS3-Mini voice routing.

Each engine then splits the text into sentence-sized chunks (`Utils.chunkText`) and speaks them in order. The active engine implements **`SpeechEngine`**: `speak(text:language:)`, `stop()`, and `shutdown()`.

### Speech engines

| Engine | Role |
| --- | --- |
| **Native (macOS)** | `AVSpeechSynthesizer`. Per-language preferred voices, a fallback voice, and built-in defaults (for example Zoe, Anna, Paulina) preferring Premium, then Enhanced. The Speech Speed slider is **0.1–3.0**; native playback uses half of that value, clamped to **0–1**. |
| **Qwen3-TTS (Local)** | MLX-Audio + `Qwen3-TTS-12Hz-0.6B-Base` (8-bit); reference voice cloning on Apple Silicon. 24 kHz streaming. Server lifecycle is owned by `Qwen3Engine`. |
| **Audio8-TTS (Local)** | MLX-Audio + `Audio8-TTS-Realistic-0.6B` (8-bit); 44.1 kHz speech with optional voice cloning on Apple Silicon. One waveform per chunk. Server lifecycle is owned by `Audio8Engine`. |
| **ZONOS3-Mini (Local)** | MLX-Audio + `mlx-community/ZONOS3-Mini` (PTQ + `keep2`); 44.1 kHz streaming, 43 languages, built-in and clone voices, speed control, 10-minute idle unload. Server lifecycle is owned by `Zonos3Engine`. |

In code, `TTSEngineType` defines **Native**, **Qwen3**, **Audio8**, and **ZONOS3-Mini**. Local MLX engines are listed only on Apple Silicon.

### Settings

**Settings** (menu bar → **Settings…** or **⌘,**) has three sections:

- **General** — **Open at Login** (`SMAppService`; macOS may ask you to approve the login item), the global shortcut recorder, and the Speech Speed slider (**0.1–3.0**, default **1.0**). Speed applies to the native engine and to ZONOS3-Mini. Qwen3 and Audio8 ignore it.
- **Speech Engine** — engine choice and engine-specific options: native voice pickers (per language, plus a fallback voice), Qwen3 voice and language, Audio8 voice, ZONOS3-Mini voice.
- **Pronunciation** — add, edit, and remove word replacements. Rules are stored in UserDefaults.

The selected engine, rate, native voice preferences, and each local engine’s voice (and Qwen3 language) are persisted across launches. A previously saved OmniVoice or Supertonic choice falls back to the native voice. Changing engines stops playback and shuts down the local server you left.

## Project layout

| Path | Purpose |
| --- | --- |
| `vocalis/App.swift` | App entry, menu bar, hotkey registration, settings window. |
| `vocalis/SpeechManager.swift` | Engine selection, text pipeline, persistence (engine, rate, native / Qwen3 / Audio8 / ZONOS3 prefs). |
| `vocalis/TextCaptureManager.swift` | Selection via accessibility, then clipboard fallback. |
| `vocalis/SpeechEngine.swift` | `TTSEngineType`, `SpeechEngine`, and local Python process shutdown. |
| `vocalis/NativeSpeechEngine.swift` | `AVSpeechSynthesizer` engine. |
| `vocalis/Qwen3Engine.swift` | Qwen3-TTS local server and streaming playback. |
| `vocalis/Audio8Engine.swift` | Audio8-TTS local server and chunked playback. |
| `vocalis/Zonos3Engine.swift` | ZONOS3-Mini local server, streaming playback, idle unload. |
| `vocalis/LocalDevEnvironment.swift` | Locate `uv` / `python3`, pick a free port, wait for `/health`. |
| `vocalis/PCMStreamingPlayer.swift` | Ordered int16 PCM playback via `AVAudioEngine`. |
| `vocalis/OrderedInt16PCMPlayback.swift` | Keeps streamed PCM chunks in utterance order. |
| `vocalis/ChunkedSynthesisCoordinator.swift` | Chunk queue and in-flight request limits for local engines. |
| `vocalis/Utils.swift` | Sanitize, Markdown cleanup, language detection, chunking. |
| `vocalis/PronunciationManager.swift` | User pronunciation substitutions. |
| `vocalis/LaunchAtLoginManager.swift` | Open at Login via `SMAppService`. |
| `vocalis/SettingsView.swift` | SwiftUI settings UI. |
| `qwen3/` | Python project (`pyproject.toml`, `server.py`, `uv.lock`, `voices/`) for Qwen3-TTS 0.6B Base via MLX-Audio. |
| `audio8/` | Python project for Audio8-TTS Realistic 0.6B via MLX-Audio. `voices` links to `qwen3/voices`. |
| `zonos3/` | Python project for ZONOS3-Mini (PTQ + `keep2`) via MLX-Audio. `voices` links to `qwen3/voices`. |

---

**Summary:** Build and run from Xcode, grant Accessibility, optionally `uv sync` in `qwen3/`, `audio8/`, and `zonos3/` for local neural TTS. Select text anywhere, press the shortcut or use the menu, and Vocalis sanitizes and speaks it with your chosen engine.
