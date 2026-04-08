# Vocalis

Vocalis is a macOS menu bar app that reads aloud the text you have selected. 

You can use the built-in **macOS** voice or a local **[OmniVoice](https://github.com/k2-fsa/OmniVoice)** server (PyTorch) that the app can start for you.

## Requirements

- **macOS** with Xcode (open `vocalis.xcodeproj` and run the **vocalis** target).
- **Accessibility** permission so the app can read the focused control’s selection (and, when needed, drive copy). On first launch, macOS should prompt you; you can also enable **Vocalis** under **System Settings → Privacy & Security → Accessibility**.
- **OmniVoice (optional):** Python **3.11+** and **[uv](https://github.com/astral-sh/uv)** are recommended. The first time the model loads, downloads can take a long time.

### Swift dependency

The app depends on **[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts)** (Swift Package Manager). Xcode resolves it from the project file.

## Setup

1. Clone the repository and open `**vocalis.xcodeproj`** in Xcode.
2. **Build and run** the Vocalis scheme. The app shows a **“V”** item in the menu bar.
3. Grant **Accessibility** if prompted (see above).

### Using OmniVoice

1. In a terminal, from the repo root:
  ```bash
   cd omnivoice
   uv sync
  ```
2. For **clone** mode, add reference audio under `**omnivoice/voices/`** (e.g. `default.wav` and optionally `default.txt`). The server and Settings UI describe voice IDs relative to those files.
3. In **Settings → Speech Engine**, choose **OmniVoice (Local)**. When you speak text, the app runs `uv run` on `**omnivoice/server.py`** (or `python3` if `uv` is missing), picks a free port starting at **5055**, waits for `**/health`**, then streams PCM from `**/synthesize**` and plays it with **AVAudioEngine**.

If the server script cannot be found, ensure you run the app from a layout where `**omnivoice/server.py`** exists (typical dev tree next to the Xcode project), or bundle/copy the server as your distribution workflow requires.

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

`**TextCaptureManager`** tries, in order:

1. **Accessibility API** — reads `kAXSelectedTextAttribute` from the focused UI element in the focused app. This avoids touching the clipboard.
2. **Clipboard fallback** — simulates **⌘C** and reads the general pasteboard if accessibility does not return text (common in some Electron or custom UI apps).

### From selection to audio

`**SpeechManager`** runs a short pipeline before any engine speaks:

1. **Trim** whitespace.
2. **Sanitize** with `**Utils.sanitizeForSpeech`** (strip HTML-like tags and comments, decode common entities, normalize whitespace) so pasted markup does not get read aloud literally.
3. **Pronunciation** substitutions from `**PronunciationManager`**.
4. **Language hint** via `**NLLanguageRecognizer`** (`Utils.detectLanguage`) for the native engine and as a hint for OmniVoice unless you set a language override in Settings.

The active engine implements `**SpeechEngine**`: `speak(text:language:)` and `stop()`.

### Speech engines


| Engine                | Role                                                                                                                                                                                         |
| --------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Native (macOS)**    | `**AVSpeechSynthesizer`**; full system voices, per-language preferred voices, rate mapping in Settings.                                                                                      |
| **OmniVoice (Local)** | FastAPI + PyTorch; modes (auto / voice design / clone), voice ID, optional instruct and reference text, speed, optional diffusion steps. Server lifecycle is owned by `**OmniVoiceEngine`**. |


In code, `**TTSEngineType**` only defines **Native** and **OmniVoice**.

### Settings

**Settings** (menu bar → **Settings…** or **⌘,**) includes the global shortcut recorder, speech speed, engine choice, engine-specific options (including OmniVoice), native voice pickers / per-language preferences, and pronunciation rules where implemented.

## Project layout (high level)


| Path                               | Purpose                                                                  |
| ---------------------------------- | ------------------------------------------------------------------------ |
| `vocalis/App.swift`                | App entry, menu bar, hotkey registration, settings window hosting.       |
| `vocalis/SpeechManager.swift`      | Engine selection, pipeline, persistence for rate / native voice prefs.   |
| `vocalis/TextCaptureManager.swift` | Selection via accessibility + clipboard fallback.                        |
| `vocalis/SpeechEngine.swift`       | `TTSEngineType` and `SpeechEngine` protocol.                             |
| `vocalis/*Engine.swift`            | `NativeSpeechEngine`, `OmniVoiceEngine`.                                 |
| `vocalis/SettingsView.swift`       | SwiftUI settings UI.                                                     |
| `omnivoice/`                       | Python project (`pyproject.toml`, `server.py`, `voices/`) for OmniVoice. |


---

**Summary:** Build and run from Xcode, grant Accessibility, optionally `uv sync` in `**omnivoice/`** for local neural TTS. Select text anywhere, press the shortcut or use the menu, and Vocalis sanitizes and speaks it with your chosen engine.