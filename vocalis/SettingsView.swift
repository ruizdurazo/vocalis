import SwiftUI
import KeyboardShortcuts
import AVFoundation

struct SettingsView: View {
    @ObservedObject var speechManager: SpeechManager
    @ObservedObject var launchAtLogin: LaunchAtLoginManager

    var body: some View {
        Form {
            Section("General") {
                Toggle("Open at Login", isOn: Binding(
                    get: { launchAtLogin.isLaunchAtLoginOn },
                    set: { launchAtLogin.setLaunchAtLogin($0) }
                ))

                if launchAtLogin.needsUserApproval {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Turn on Vocalis under Login Items to finish enabling Open at Login.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Open Login Items Settings…") {
                            launchAtLogin.openLoginItemsSettings()
                        }
                    }
                }

                if let message = launchAtLogin.lastErrorMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                LabeledContent("Speak Selected Text") {
                    KeyboardShortcuts.Recorder(for: .speakSelectedText)
                }
                
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Speech Speed")
                        Spacer()
                        Text(String(format: "%.2f", speechManager.speechRate))
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(speechManager.speechRate) },
                            set: { speechManager.speechRate = Float($0) }
                        ),
                        in: 0.1...3.0
                    )
                }
            }
            
            Section("Speech Engine") {
                Picker("Engine", selection: $speechManager.currentEngineType) {
                    ForEach(TTSEngineType.enabledCases) { engine in
                       Text(engine.rawValue).tag(engine)
                    }
                }
                .pickerStyle(.menu)
                .padding(.vertical, 4)

                if speechManager.currentEngineType == .native {
                    GroupBox("Native Voice Preferences") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(speechManager.availableVoiceGroups) { group in
                                Picker("Voice (\(group.id))",
                                    selection: Binding<String>(
                                        get: { speechManager.preferredNativeVoiceIdentifier(forBaseLanguageCode: group.id) },
                                        set: { newId in
                                            DispatchQueue.main.async {
                                                speechManager.setPreferredNativeVoiceIdentifier(newId, forBaseLanguageCode: group.id)
                                            }
                                        }
                                    )
                                ) {
                                    Text(defaultVoiceLabel(for: group.id)).tag("")
                                    ForEach(group.voices, id: \.identifier) { voice in
                                        Text("\(voice.name) (\(voice.language), \(qualityLabel(for: voice)))").tag(voice.identifier)
                                    }
                                }
                            }

                            Divider()

                            Picker("Fallback Voice",
                                selection: Binding<String>(
                                    get: { speechManager.selectedVoice?.identifier ?? "" },
                                    set: { newId in
                                        DispatchQueue.main.async {
                                            speechManager.selectedVoice = speechManager.allVoices.first(where: { $0.identifier == newId })
                                        }
                                    }
                                )
                            ) {
                                ForEach(speechManager.allVoices, id: \.identifier) { voice in
                                    Text("\(voice.name) (\(voice.language))").tag(voice.identifier)
                                }
                            }
                        }
                        .padding(8)
                    }
                } else if speechManager.currentEngineType == .omnivoice {
                    GroupBox("OmniVoice") {
                        VStack(alignment: .leading, spacing: 10) {
                            Picker("Diffusion steps", selection: $speechManager.omniVoiceNumStep) {
                                ForEach(OmniVoiceDiffusionStepsPreset.allCases) { preset in
                                    Text(preset.menuTitle).tag(preset.rawValue)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                        .padding(8)
                    }
                } else if speechManager.currentEngineType == .supertonic {
                    GroupBox("Supertonic 3") {
                        VStack(alignment: .leading, spacing: 10) {
                            Picker("Voice", selection: $speechManager.supertonicVoiceName) {
                                ForEach(SupertonicBuiltinVoice.allCases) { voice in
                                    Text(voice.menuTitle).tag(voice.rawValue)
                                }
                            }
                            .pickerStyle(.menu)

                            Picker("Quality (steps)", selection: $speechManager.supertonicSteps) {
                                ForEach(SupertonicStepsPreset.allCases) { preset in
                                    Text(preset.menuTitle).tag(preset.rawValue)
                                }
                            }
                            .pickerStyle(.menu)

                            LabeledContent("Language override") {
                                TextField("e.g. en (empty = auto)", text: $speechManager.supertonicLanguageOverride)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: 220)
                            }

                            // Text("First run downloads the ONNX model (requires network). CPU inference via `uv run supertonic serve` from the supertonic/ folder.")
                            //     .font(.caption)
                            //     .foregroundStyle(.secondary)
                            //     .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(8)
                    }
                } else if speechManager.currentEngineType == .qwen3 {
                    GroupBox("Qwen3-TTS") {
                        VStack(alignment: .leading, spacing: 10) {
                            Picker("Voice", selection: $speechManager.qwen3VoiceName) {
                                ForEach(Qwen3BuiltinVoice.allCases) { voice in
                                    Text(voice.menuTitle).tag(voice.rawValue)
                                }
                            }
                            .pickerStyle(.menu)

                            Picker("Language", selection: $speechManager.qwen3LanguageOverride) {
                                ForEach(Qwen3LanguageOverride.allCases) { language in
                                    Text(language.menuTitle).tag(language.rawValue)
                                }
                            }
                            .pickerStyle(.menu)

                            Text("Voice Auto picks `qwen3/voices/<lang>.wav` from detected language (en/de/es/fr/it), otherwise `default`. Language forces Qwen’s `lang_code` and also steers Auto voice selection. Speech Speed is not applied for this engine yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Text("Runs locally via `uv run server.py` from qwen3/ (Apple Silicon / MLX). First run downloads the 0.6B Base weights from Hugging Face and can take several minutes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Text("Apache-2.0. Model: Qwen3-TTS-12Hz-0.6B-Base via MLX-Audio.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(8)
                    }
                }
            }
            
            Section("Pronunciation") {
                PronunciationSettingsView(pronunciationManager: speechManager.pronunciationManager)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            launchAtLogin.refreshStatus()
            VocalisForegroundActivation.activateAndOrderKeyWindowFront()
        }
    }
    
    private func qualityLabel(for voice: AVSpeechSynthesisVoice) -> String {
        // Use rawValue comparison for reliability across macOS versions
        // Default = 1, Enhanced = 2, Premium = 3
        switch voice.quality.rawValue {
        case 3: return "Premium"
        case 2: return "Enhanced"
        default: return "Default"
        }
    }
    
    private func defaultVoiceLabel(for languageCode: String) -> String {
        if let defaultName = speechManager.defaultVoiceName(forBaseLanguageCode: languageCode) {
            return "Default (\(defaultName))"
        }
        return "System Default"
    }
}

struct PronunciationSettingsView: View {
    @ObservedObject var pronunciationManager: PronunciationManager
    @State private var editingReplacement: PronunciationReplacement?
    @State private var showingAddDialog = false
    @State private var newOriginal = ""
    @State private var newReplacement = ""
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Define custom pronunciation rules for technical terms and acronyms.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            
            if pronunciationManager.replacements.isEmpty {
                Text("No pronunciation rules defined.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(pronunciationManager.replacements.enumerated()), id: \.element.id) { index, replacement in
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(replacement.original)
                                            .font(.headline)
                                        Text("→ \(replacement.replacement)")
                                            .font(.subheadline)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    if replacement.ignoreCase {
                                        Text("Case-insensitive")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    editingReplacement = replacement
                                    newOriginal = replacement.original
                                    newReplacement = replacement.replacement
                                    showingAddDialog = true
                                }
                                .contextMenu {
                                    Button("Delete", role: .destructive) {
                                        pronunciationManager.removeReplacement(at: IndexSet(integer: index))
                                    }
                                }
                                if index < pronunciationManager.replacements.count - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 360)
                .scrollIndicators(.automatic)
            }
            
            Button(action: {
                newOriginal = ""
                newReplacement = ""
                editingReplacement = nil
                showingAddDialog = true
            }) {
                Label("Add Rule", systemImage: "plus")
            }
            .buttonStyle(.glass)
        }
        .sheet(isPresented: $showingAddDialog) {
            PronunciationEditView(
                original: $newOriginal,
                replacement: $newReplacement,
                isEditing: editingReplacement != nil,
                onSave: {
                    if let editing = editingReplacement {
                        var updated = editing
                        updated.original = newOriginal
                        updated.replacement = newReplacement
                        pronunciationManager.updateReplacement(updated)
                    } else {
                        let new = PronunciationReplacement(
                            original: newOriginal,
                            replacement: newReplacement,
                            ignoreCase: true
                        )
                        pronunciationManager.addReplacement(new)
                    }
                    newOriginal = ""
                    newReplacement = ""
                    editingReplacement = nil
                    showingAddDialog = false
                },
                onCancel: {
                    newOriginal = ""
                    newReplacement = ""
                    editingReplacement = nil
                    showingAddDialog = false
                }
            )
        }
    }
}

struct PronunciationEditView: View {
    @Binding var original: String
    @Binding var replacement: String
    let isEditing: Bool
    let onSave: () -> Void
    let onCancel: () -> Void
    @FocusState private var isOriginalFocused: Bool
    
    var body: some View {
        VStack(spacing: 20) {
            Text(isEditing ? "Edit Pronunciation Rule" : "Add Pronunciation Rule")
                .font(.headline)
                .padding(.top)
            
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("Original Text") {
                    TextField("e.g., EBITDA", text: $original)
                        .textFieldStyle(.roundedBorder)
                        .focused($isOriginalFocused)
                }
                
                LabeledContent("Replacement") {
                    TextField("e.g., ee bit da", text: $replacement)
                        .textFieldStyle(.roundedBorder)
                }
                
                Text("The replacement text will be spoken instead of the original text.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()
            
            HStack {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.escape)
                Spacer()
                Button("Save", action: onSave)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.return)
                    .disabled(original.isEmpty || replacement.isEmpty)
            }
            .padding()
        }
        .frame(width: 400)
        .onAppear {
            isOriginalFocused = true
        }
    }
}
