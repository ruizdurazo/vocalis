# Vocalis

Vocalis is a macOS menu bar app that reads aloud the text you have selected.

You can use the built-in **macOS** voice, a local **[Qwen3-TTS](https://huggingface.co/Qwen/Qwen3-TTS-12Hz-0.6B-Base)** server (MLX via [MLX-Audio](https://github.com/Blaizzy/mlx-audio)), a local **[Audio8-TTS](https://huggingface.co/Edge0/Audio8-TTS-Realistic-0.6b)** server (MLX via MLX-Audio), or a local **[ZONOS3-Mini](https://huggingface.co/Zyphra/ZONOS3-Mini)** server (MLX via MLX-Audio).

## Requirements

- **macOS** with Xcode (open `vocalis.xcodeproj` and run the **vocalis** target).
- **Accessibility** permission so the app can read the focused control’s selection (and, when needed, drive copy). On first launch, macOS should prompt you; you can also enable **Vocalis** under **System Settings → Privacy & Security → Accessibility**.
- **Qwen3-TTS (optional, Apple Silicon):** Python **3.11+** and **uv**; run `uv sync` in `qwen3/`. Requires an M-series Mac (MLX). Uses the 0.6B Base clone model (`mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit`). Apache-2.0.
- **Audio8-TTS (optional, Apple Silicon):** Python **3.11+** and **uv**; run `uv sync` in `audio8/`. Requires an M-series Mac (MLX). Uses the Realistic 0.6B model (`nativ-community/Audio8-TTS-Realistic-0.6b-8bit`, converted from `Edge0/Audio8-TTS-Realistic-0.6b`). Apache-2.0. 44.1 kHz. The upstream checkpoint expects a CUDA GPU; Vocalis runs the MLX build instead.
- **ZONOS3-Mini (optional, Apple Silicon):** Python **3.11+** and **uv**; run `uv sync` in `zonos3/`. Requires an M-series Mac (MLX). Uses the lean PTQ + `keep2_plain` checkpoint (`mlx-community/ZONOS3-Mini`, ~1.4 GB on disk, 100M active / 886M total MoE, 44.1 kHz streaming, 43 languages). Apache-2.0.

### Swift dependency

The app depends on **[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts)** (Swift Package Manager). Xcode resolves it from the project file.

## Setup

1. Clone the repository and open `**vocalis.xcodeproj`\*\* in Xcode.
2. **Build and run** the Vocalis scheme. The app shows a **“V”** item in the menu bar.
3. Grant **Accessibility** if prompted (see above).

### Using Qwen3-TTS

1. In a terminal, from the repo root:
   ```bash
   cd qwen3
   uv sync
   ```
2. In **Settings → Speech Engine**, choose **Qwen3-TTS (Local)** (Apple Silicon only). When you speak text, the app runs `**uv run server.py**` from the `**qwen3/`** directory, binds a free port starting at **8080**, waits until **`GET /health`** returns **200** (after the model finishes loading), then calls **`POST /v1/audio/speech`** with **`stream: true`** and **`response_format: "pcm"`**. Audio is raw **PCM16** (header `X-Sample-Rate`, typically **24 kHz**); Vocalis plays it with **AVAudioEngine\*\*.

The server preloads **`mlx-community/Qwen3-TTS-12Hz-0.6B-Base-8bit`** at startup. First launch downloads weights from Hugging Face.

**Voice cloning:** **Default** clones from `qwen3/voices/default.wav` (+ `default.txt` transcript). Replace those files (or add another `qwen3/voices/<id>.wav` + `.txt` and select it once the Settings picker is extended) to change the speaker. Use **Language** in Settings to force Qwen’s `lang_code` (`Auto` uses system language detection). Speech Speed is not applied for this engine yet.

If the `qwen3` project cannot be found, run the app from a dev tree where `qwen3/pyproject.toml` sits next to the Xcode project.

### Using Audio8-TTS

1. In a terminal, from the repo root:
   ```bash
   cd audio8
   uv sync
   ```
2. In **Settings → Speech Engine**, choose **Audio8-TTS (Local)** (Apple Silicon only). When you speak text, the app runs `uv run server.py` from `audio8/`, binds a free port starting at **8090**, waits until **`GET /health`** returns **200** (after the model finishes loading), then calls **`POST /v1/audio/speech`** with **`response_format: "pcm"`**. Audio is raw **PCM16** (header `X-Sample-Rate`, **44.1 kHz**). Audio8 returns one waveform per request, so Vocalis splits the selection into short chunks and plays them in order with **AVAudioEngine**.

The server preloads **`nativ-community/Audio8-TTS-Realistic-0.6b-8bit`** at startup. First launch downloads weights from Hugging Face.

**Voice:** **Built-in** uses the model’s own voice (no reference clip). **Auto** clones from `audio8/voices/<lang>.wav` (those files are the shared `qwen3/voices` clips) for en/de/es/fr/it, otherwise `default`. The reference transcript must match the clip. Language follows the text (23 languages). Speech Speed is not applied for this engine yet.

If the `audio8` project cannot be found, run the app from a dev tree where `audio8/pyproject.toml` sits next to the Xcode project.

### Using ZONOS3-Mini

1. In a terminal, from the repo root:
   ```bash
   cd zonos3
   uv sync
   ```
2. In **Settings → Speech Engine**, choose **ZONOS3-Mini (Local)** (Apple Silicon only). When you speak text, the app runs `uv run server.py` from `zonos3/`, binds a free port starting at **8100**, waits until **`GET /health`** returns **200**, then calls **`POST /v1/audio/speech`** with **`stream: true`** and **`response_format: "pcm"`**. Audio is streamed raw **PCM16** at **44.1 kHz** and played with **AVAudioEngine**.

The server preloads **`mlx-community/ZONOS3-Mini`** (4-bit experts / 8-bit mixers PTQ backbone + pruned `keep2_plain` decoder) with a 512 MiB MLX cache cap and shuts down automatically after **10 minutes** of inactivity to keep idle RAM at zero.

**Voice & Speed:** **Auto (built-in by language)** maps detected languages to ZONOS3-Mini’s bundled 192-d speaker presets without loading the speaker encoder. **Auto (clone by language)** and individual clone entries use `zonos3/voices/<id>.wav` (symlinked to `qwen3/voices`, no `.txt` transcript required), caching the 192-d embedding and unloading the speaker encoder immediately afterward. **Speech Speed** in Settings maps to ZONOS3-Mini’s speaking-rate control (clamped to `0.5×–2.0×`).

If the `zonos3` project cannot be found, run the app from a dev tree where `zonos3/pyproject.toml` sits next to the Xcode project.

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
2. For **Qwen3**, **Audio8**, and **ZONOS3-Mini**, `Utils.prepareTextForLocalEngines` (newline pauses + Markdown strip) runs on the trimmed text before sanitize.
3. **Sanitize** with `**Utils.sanitizeForSpeech`\*\* (strip HTML-like tags and comments, decode common entities, normalize whitespace) so pasted markup does not get read aloud literally.
4. **Pronunciation** substitutions from `**PronunciationManager**`.
5. **Language hint** via `NLLanguageRecognizer` (`Utils.detectLanguage`) for the native engine, for Qwen3’s `lang_code` unless you set a language override, for Audio8 voice routing, and for ZONOS3-Mini voice routing & text normalization.

The active engine implements `**SpeechEngine**`: `speak(text:language:)` and `stop()`.

### Speech engines

| Engine                   | Role                                                                                                                                                                                           |
| ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Native (macOS)**       | `AVSpeechSynthesizer`; full system voices, per-language preferred voices, rate mapping in Settings.                                                                                            |
| **Qwen3-TTS (Local)**    | MLX-Audio + `Qwen3-TTS-12Hz-0.6B-Base` (8-bit); reference voice cloning on Apple Silicon. Server lifecycle is owned by `Qwen3Engine`.                                                          |
| **Audio8-TTS (Local)**   | MLX-Audio + `Audio8-TTS-Realistic-0.6B` (8-bit); 44.1 kHz speech with optional voice cloning on Apple Silicon. Server lifecycle is owned by `Audio8Engine`.                                  |
| **ZONOS3-Mini (Local)**  | MLX-Audio + `mlx-community/ZONOS3-Mini` (PTQ + `keep2`); 44.1 kHz streaming, 43 languages, built-in & clone voices, speed control, 10 min idle unload. Server lifecycle is owned by `Zonos3Engine`. |

In code, `TTSEngineType` defines **Native**, **Qwen3**, **Audio8**, and **ZONOS3-Mini** (local MLX engines are listed only on Apple Silicon).

### Settings

**Settings** (menu bar → **Settings…** or **⌘,**) includes the global shortcut recorder, speech speed, engine choice, engine-specific options, native voice pickers / per-language preferences, and pronunciation rules. The selected engine is persisted across launches. A previously saved OmniVoice or Supertonic choice falls back to the native voice.

## Project layout (high level)

| Path                               | Purpose                                                                                                |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `vocalis/App.swift`                | App entry, menu bar, hotkey registration, settings window hosting.                                     |
| `vocalis/SpeechManager.swift`      | Engine selection, pipeline, persistence (engine, rate, native / Qwen3 / Audio8 prefs). |
| `vocalis/TextCaptureManager.swift` | Selection via accessibility + clipboard fallback.                                                      |
| `vocalis/SpeechEngine.swift`       | `TTSEngineType` and `SpeechEngine` protocol.                                                           |
| `vocalis/*Engine.swift`            | `NativeSpeechEngine`, `Qwen3Engine`, `Audio8Engine`, `Zonos3Engine`.                                   |
| `vocalis/SettingsView.swift`       | SwiftUI settings UI.                                                                                   |
| `qwen3/`                           | Python project (`pyproject.toml`, `server.py`, `uv.lock`) for Qwen3-TTS 0.6B Base via MLX-Audio.       |
| `audio8/`                          | Python project (`pyproject.toml`, `server.py`, `uv.lock`) for Audio8-TTS Realistic 0.6B via MLX-Audio. `voices` links to `qwen3/voices`. |
| `zonos3/`                          | Python project (`pyproject.toml`, `server.py`, `uv.lock`) for ZONOS3-Mini (PTQ + `keep2`) via MLX-Audio. `voices` links to `qwen3/voices`. |

---

**Summary:** Build and run from Xcode, grant Accessibility, optionally `uv sync` in `qwen3/`, `audio8/`, and `zonos3/` for local neural TTS. Select text anywhere, press the shortcut or use the menu, and Vocalis sanitizes and speaks it with your chosen engine.
