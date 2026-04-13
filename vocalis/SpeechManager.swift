import Foundation
import Combine
import AVFoundation

class SpeechManager: ObservableObject {
    private static let nativePreferredVoicesByLanguageDefaultsKey = "nativePreferredVoicesByLanguage"
    private static let speechRateDefaultsKey = "speechRate"
    private static let omniVoiceNumStepDefaultsKey = "omniVoiceNumStep"

    @Published var currentEngineType: TTSEngineType = .native {
        didSet {
            guard TTSEngineType.enabledCases.contains(currentEngineType) else {
                if currentEngineType != .native {
                    currentEngineType = .native
                }
                return
            }
            updateEngine()
        }
    }

    // MARK: - Native engine settings

    @Published var selectedVoice: AVSpeechSynthesisVoice? = AVSpeechSynthesisVoice(language: "en-US") {
        didSet {
            nativeEngine.selectedVoice = selectedVoice
        }
    }

    @Published var preferredNativeVoiceIdentifierByLanguageCode: [String: String] = [:] {
        didSet {
            nativeEngine.preferredVoiceIdentifierByLanguageCode = preferredNativeVoiceIdentifierByLanguageCode
            persistPreferredNativeVoices()
        }
    }

    @Published var speechRate: Float = 1.0 {
        didSet {
            let nativeRate = min(1.0, max(0.0, speechRate * 0.5))
            nativeEngine.speechRate = nativeRate
            omniVoiceEngine.speed = speechRate
            UserDefaults.standard.set(speechRate, forKey: Self.speechRateDefaultsKey)
        }
    }

    /// Diffusion `num_step` for OmniVoice; must be one of `OmniVoiceDiffusionStepsPreset`.
    @Published var omniVoiceNumStep: Int = OmniVoiceDiffusionStepsPreset.low.rawValue {
        didSet {
            let normalized = OmniVoiceDiffusionStepsPreset.normalizedStepCount(omniVoiceNumStep)
            if normalized != omniVoiceNumStep {
                omniVoiceNumStep = normalized
                return
            }
            omniVoiceEngine.numStep = normalized
            UserDefaults.standard.set(normalized, forKey: Self.omniVoiceNumStepDefaultsKey)
        }
    }

    // MARK: - Voice Data

    struct VoiceGroup: Identifiable {
        let id: String
        let voices: [AVSpeechSynthesisVoice]
    }

    @Published var availableVoiceGroups: [VoiceGroup] = []
    @Published var allVoices: [AVSpeechSynthesisVoice] = []

    let pronunciationManager = PronunciationManager()

    var isSpeaking: Bool {
        engine.isSpeaking
    }

    private var engine: SpeechEngine
    private var nativeEngine = NativeSpeechEngine()
    private var omniVoiceEngine = OmniVoiceEngine()

    init() {
        self.engine = nativeEngine
        self.preferredNativeVoiceIdentifierByLanguageCode = Self.loadPreferredNativeVoices()
        if UserDefaults.standard.object(forKey: Self.speechRateDefaultsKey) != nil {
            self.speechRate = UserDefaults.standard.float(forKey: Self.speechRateDefaultsKey)
        } else {
            self.speechRate = 1.0
        }

        let nativeRate = min(1.0, max(0.0, speechRate * 0.5))
        nativeEngine.selectedVoice = selectedVoice
        nativeEngine.speechRate = nativeRate
        nativeEngine.preferredVoiceIdentifierByLanguageCode = preferredNativeVoiceIdentifierByLanguageCode

        omniVoiceEngine.speed = speechRate

        if let stored = UserDefaults.standard.object(forKey: Self.omniVoiceNumStepDefaultsKey) as? Int {
            omniVoiceNumStep = OmniVoiceDiffusionStepsPreset.normalizedStepCount(stored)
        } else {
            omniVoiceNumStep = OmniVoiceDiffusionStepsPreset.low.rawValue
        }
        omniVoiceEngine.numStep = omniVoiceNumStep
        UserDefaults.standard.set(omniVoiceNumStep, forKey: Self.omniVoiceNumStepDefaultsKey)

        if !TTSEngineType.enabledCases.contains(currentEngineType) {
            currentEngineType = .native
        } else {
            updateEngine()
        }

        refreshVoices()
    }

    func refreshVoices() {
        let voices = AVSpeechSynthesisVoice.speechVoices()
            .sorted { lhs, rhs in
                if lhs.language == rhs.language { return lhs.name < rhs.name }
                return lhs.language < rhs.language
            }

        self.allVoices = voices

        let grouped = Dictionary(grouping: voices) { voice in
            String(voice.language.split(separator: "-").first ?? "")
        }

        self.availableVoiceGroups = grouped.keys
            .filter { !$0.isEmpty }
            .sorted()
            .map { langCode in
                let langVoices = (grouped[langCode] ?? []).sorted { lhs, rhs in
                    if lhs.quality != rhs.quality { return lhs.quality.rawValue > rhs.quality.rawValue }
                    if lhs.language != rhs.language { return lhs.language < rhs.language }
                    return lhs.name < rhs.name
                }
                return VoiceGroup(id: langCode, voices: langVoices)
            }
    }

    private func updateEngine() {
        engine.stop()
        switch currentEngineType {
        case .native:
            engine = nativeEngine
        case .omnivoice:
            engine = omniVoiceEngine
            omniVoiceEngine.speed = speechRate
        }
    }

    func speak(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let beforeSanitize =
            currentEngineType == .omnivoice
            ? Utils.omniVoiceNormalizeMarkdownForSpeech(
                Utils.omniVoicePauseMarkersForNewlines(trimmed)
            )
            : trimmed
        let sanitized = Utils.sanitizeForSpeech(beforeSanitize)
        guard !sanitized.isEmpty else { return }

        let processedText = pronunciationManager.process(text: sanitized)
        let detectedLanguage = Utils.detectLanguage(text: processedText)
        if currentEngineType == .omnivoice {
            omniVoiceEngine.speed = speechRate
        }
        engine.speak(text: processedText, language: detectedLanguage)
    }

    func stopSpeaking() {
        engine.stop()
    }

    func preferredNativeVoiceIdentifier(forBaseLanguageCode languageCode: String) -> String {
        preferredNativeVoiceIdentifierByLanguageCode[languageCode] ?? ""
    }

    func defaultVoiceName(forBaseLanguageCode languageCode: String) -> String? {
        nativeEngine.defaultVoiceNamesByLanguage[languageCode]
    }

    func setPreferredNativeVoiceIdentifier(_ identifier: String, forBaseLanguageCode languageCode: String) {
        if identifier.isEmpty {
            preferredNativeVoiceIdentifierByLanguageCode.removeValue(forKey: languageCode)
        } else {
            preferredNativeVoiceIdentifierByLanguageCode[languageCode] = identifier
        }
    }

    private func persistPreferredNativeVoices() {
        do {
            let data = try JSONEncoder().encode(preferredNativeVoiceIdentifierByLanguageCode)
            UserDefaults.standard.set(data, forKey: Self.nativePreferredVoicesByLanguageDefaultsKey)
        } catch {}
    }

    private static func loadPreferredNativeVoices() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: nativePreferredVoicesByLanguageDefaultsKey) else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
