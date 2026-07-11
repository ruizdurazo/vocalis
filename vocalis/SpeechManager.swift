import Foundation
import Combine
import AVFoundation

class SpeechManager: ObservableObject {
    private static let nativePreferredVoicesByLanguageDefaultsKey = "nativePreferredVoicesByLanguage"
    private static let speechRateDefaultsKey = "speechRate"
    private static let omniVoiceNumStepDefaultsKey = "omniVoiceNumStep"
    private static let ttsEngineTypeDefaultsKey = "ttsEngineType"
    private static let supertonicVoiceDefaultsKey = "supertonicVoice"
    private static let supertonicStepsDefaultsKey = "supertonicSteps"
    private static let supertonicLanguageOverrideDefaultsKey = "supertonicLanguageOverride"
    private static let qwen3VoiceDefaultsKey = "qwen3Voice"
    private static let qwen3LanguageOverrideDefaultsKey = "qwen3LanguageOverride"

    @Published var currentEngineType: TTSEngineType = .native {
        didSet {
            guard TTSEngineType.enabledCases.contains(currentEngineType) else {
                if currentEngineType != .native {
                    currentEngineType = .native
                }
                return
            }
            UserDefaults.standard.set(currentEngineType.rawValue, forKey: Self.ttsEngineTypeDefaultsKey)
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
            supertonicEngine.speed = speechRate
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

    // MARK: - Supertonic engine settings

    @Published var supertonicVoiceName: String = SupertonicBuiltinVoice.m1.rawValue {
        didSet {
            let allowed = Set(SupertonicBuiltinVoice.allCases.map(\.rawValue))
            if !allowed.contains(supertonicVoiceName) {
                supertonicVoiceName = SupertonicBuiltinVoice.m1.rawValue
                return
            }
            supertonicEngine.voiceName = supertonicVoiceName
            UserDefaults.standard.set(supertonicVoiceName, forKey: Self.supertonicVoiceDefaultsKey)
        }
    }

    @Published var supertonicSteps: Int = SupertonicStepsPreset.s12.rawValue {
        didSet {
            let normalized = SupertonicStepsPreset.normalized(supertonicSteps)
            if normalized != supertonicSteps {
                supertonicSteps = normalized
                return
            }
            supertonicEngine.steps = normalized
            UserDefaults.standard.set(normalized, forKey: Self.supertonicStepsDefaultsKey)
        }
    }

    @Published var supertonicLanguageOverride: String = "" {
        didSet {
            supertonicEngine.languageOverride = supertonicLanguageOverride
            UserDefaults.standard.set(supertonicLanguageOverride, forKey: Self.supertonicLanguageOverrideDefaultsKey)
        }
    }

    // MARK: - Qwen3 engine settings

    @Published var qwen3VoiceName: String = Qwen3BuiltinVoice.defaultVoice.rawValue {
        didSet {
            let allowed = Set(Qwen3BuiltinVoice.allCases.map(\.rawValue))
            if !allowed.contains(qwen3VoiceName) {
                qwen3VoiceName = Qwen3BuiltinVoice.defaultVoice.rawValue
                return
            }
            qwen3Engine.voiceName = qwen3VoiceName
            UserDefaults.standard.set(qwen3VoiceName, forKey: Self.qwen3VoiceDefaultsKey)
        }
    }

    @Published var qwen3LanguageOverride: String = Qwen3LanguageOverride.auto.rawValue {
        didSet {
            let normalized = Qwen3LanguageOverride.normalized(qwen3LanguageOverride).rawValue
            if normalized != qwen3LanguageOverride {
                qwen3LanguageOverride = normalized
                return
            }
            qwen3Engine.languageOverride = normalized
            UserDefaults.standard.set(normalized, forKey: Self.qwen3LanguageOverrideDefaultsKey)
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
    private var supertonicEngine = SupertonicEngine()
    private var qwen3Engine = Qwen3Engine()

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
        supertonicEngine.speed = speechRate

        if let stored = UserDefaults.standard.object(forKey: Self.omniVoiceNumStepDefaultsKey) as? Int {
            omniVoiceNumStep = OmniVoiceDiffusionStepsPreset.normalizedStepCount(stored)
        } else {
            omniVoiceNumStep = OmniVoiceDiffusionStepsPreset.low.rawValue
        }
        omniVoiceEngine.numStep = omniVoiceNumStep
        UserDefaults.standard.set(omniVoiceNumStep, forKey: Self.omniVoiceNumStepDefaultsKey)

        if let v = UserDefaults.standard.string(forKey: Self.supertonicVoiceDefaultsKey),
           SupertonicBuiltinVoice.allCases.map(\.rawValue).contains(v) {
            supertonicVoiceName = v
        } else {
            supertonicVoiceName = SupertonicBuiltinVoice.m1.rawValue
        }
        supertonicEngine.voiceName = supertonicVoiceName

        if let storedSteps = UserDefaults.standard.object(forKey: Self.supertonicStepsDefaultsKey) as? Int {
            supertonicSteps = SupertonicStepsPreset.normalized(storedSteps)
        } else {
            supertonicSteps = SupertonicStepsPreset.s12.rawValue
        }
        supertonicEngine.steps = supertonicSteps

        if let lo = UserDefaults.standard.string(forKey: Self.supertonicLanguageOverrideDefaultsKey) {
            supertonicLanguageOverride = lo
        }
        supertonicEngine.languageOverride = supertonicLanguageOverride

        if let qv = UserDefaults.standard.string(forKey: Self.qwen3VoiceDefaultsKey),
           Qwen3BuiltinVoice.allCases.map(\.rawValue).contains(qv) {
            qwen3VoiceName = qv
        } else {
            qwen3VoiceName = Qwen3BuiltinVoice.defaultVoice.rawValue
        }
        qwen3Engine.voiceName = qwen3VoiceName

        if let ql = UserDefaults.standard.string(forKey: Self.qwen3LanguageOverrideDefaultsKey) {
            qwen3LanguageOverride = Qwen3LanguageOverride.normalized(ql).rawValue
        } else {
            qwen3LanguageOverride = Qwen3LanguageOverride.auto.rawValue
        }
        qwen3Engine.languageOverride = qwen3LanguageOverride

        if let raw = UserDefaults.standard.string(forKey: Self.ttsEngineTypeDefaultsKey),
           let persisted = TTSEngineType(rawValue: raw),
           TTSEngineType.enabledCases.contains(persisted) {
            currentEngineType = persisted
        } else if !TTSEngineType.enabledCases.contains(currentEngineType) {
            currentEngineType = .native
            updateEngine()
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
        case .supertonic:
            engine = supertonicEngine
            supertonicEngine.speed = speechRate
        case .qwen3:
            engine = qwen3Engine
            qwen3Engine.voiceName = qwen3VoiceName
            qwen3Engine.languageOverride = qwen3LanguageOverride
        }
    }

    func speak(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let beforeSanitize =
            (currentEngineType == .omnivoice || currentEngineType == .supertonic
                || currentEngineType == .qwen3)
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
        if currentEngineType == .supertonic {
            supertonicEngine.speed = speechRate
        }
        if currentEngineType == .qwen3 {
            qwen3Engine.voiceName = qwen3VoiceName
            qwen3Engine.languageOverride = qwen3LanguageOverride
        }

        engine.speak(text: processedText, language: detectedLanguage)
    }

    func stopSpeaking() {
        engine.stop()
    }

    /// Stops playback and shuts down any local Python TTS servers (OmniVoice, Supertonic, Qwen3).
    func shutdown() {
        engine.stop()
        omniVoiceEngine.shutdown()
        supertonicEngine.shutdown()
        qwen3Engine.shutdown()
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
