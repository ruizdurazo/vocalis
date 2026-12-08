import Foundation
import Combine
import AVFoundation

class SpeechManager: ObservableObject {
    private static let nativePreferredVoicesByLanguageDefaultsKey = "nativePreferredVoicesByLanguage"
    private static let speechRateDefaultsKey = "speechRate"
    private static let ttsEngineTypeDefaultsKey = "ttsEngineType"
    private static let qwen3VoiceDefaultsKey = "qwen3Voice"
    private static let qwen3LanguageOverrideDefaultsKey = "qwen3LanguageOverride"
    private static let audio8VoiceDefaultsKey = "audio8Voice"
    private static let zonos3VoiceDefaultsKey = "zonos3Voice"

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
            zonos3Engine.speechRate = speechRate
            UserDefaults.standard.set(speechRate, forKey: Self.speechRateDefaultsKey)
        }
    }

    // MARK: - Qwen3 engine settings

    @Published var qwen3VoiceName: String = Qwen3BuiltinVoice.auto.rawValue {
        didSet {
            let allowed = Set(Qwen3BuiltinVoice.allCases.map(\.rawValue))
            if !allowed.contains(qwen3VoiceName) {
                qwen3VoiceName = Qwen3BuiltinVoice.auto.rawValue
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

    // MARK: - Audio8 engine settings

    @Published var audio8VoiceName: String = Audio8BuiltinVoice.builtin.rawValue {
        didSet {
            let allowed = Set(Audio8BuiltinVoice.allCases.map(\.rawValue))
            if !allowed.contains(audio8VoiceName) {
                audio8VoiceName = Audio8BuiltinVoice.builtin.rawValue
                return
            }
            audio8Engine.voiceName = audio8VoiceName
            UserDefaults.standard.set(audio8VoiceName, forKey: Self.audio8VoiceDefaultsKey)
        }
    }

    // MARK: - ZONOS3-Mini engine settings

    @Published var zonos3VoiceName: String = Zonos3Voice.autoBuiltin.rawValue {
        didSet {
            let allowed = Set(Zonos3Voice.allCases.map(\.rawValue))
            if !allowed.contains(zonos3VoiceName) {
                zonos3VoiceName = Zonos3Voice.autoBuiltin.rawValue
                return
            }
            zonos3Engine.voiceName = zonos3VoiceName
            UserDefaults.standard.set(zonos3VoiceName, forKey: Self.zonos3VoiceDefaultsKey)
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
    private var qwen3Engine = Qwen3Engine()
    private var audio8Engine = Audio8Engine()
    private var zonos3Engine = Zonos3Engine()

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
        zonos3Engine.speechRate = speechRate

        if let qv = UserDefaults.standard.string(forKey: Self.qwen3VoiceDefaultsKey),
           Qwen3BuiltinVoice.allCases.map(\.rawValue).contains(qv) {
            qwen3VoiceName = qv
        } else {
            qwen3VoiceName = Qwen3BuiltinVoice.auto.rawValue
        }
        qwen3Engine.voiceName = qwen3VoiceName

        if let ql = UserDefaults.standard.string(forKey: Self.qwen3LanguageOverrideDefaultsKey) {
            qwen3LanguageOverride = Qwen3LanguageOverride.normalized(ql).rawValue
        } else {
            qwen3LanguageOverride = Qwen3LanguageOverride.auto.rawValue
        }
        qwen3Engine.languageOverride = qwen3LanguageOverride

        if let av = UserDefaults.standard.string(forKey: Self.audio8VoiceDefaultsKey),
           Audio8BuiltinVoice.allCases.map(\.rawValue).contains(av) {
            audio8VoiceName = av
        } else {
            audio8VoiceName = Audio8BuiltinVoice.builtin.rawValue
        }
        audio8Engine.voiceName = audio8VoiceName

        if let zv = UserDefaults.standard.string(forKey: Self.zonos3VoiceDefaultsKey),
           Zonos3Voice.allCases.map(\.rawValue).contains(zv) {
            zonos3VoiceName = zv
        } else {
            zonos3VoiceName = Zonos3Voice.autoBuiltin.rawValue
        }
        zonos3Engine.voiceName = zonos3VoiceName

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
        if currentEngineType != .qwen3 {
            qwen3Engine.discardRunningServer()
        }
        if currentEngineType != .audio8 {
            audio8Engine.discardRunningServer()
        }
        if currentEngineType != .zonos3 {
            zonos3Engine.discardRunningServer()
        }
        switch currentEngineType {
        case .native:
            engine = nativeEngine
        case .qwen3:
            engine = qwen3Engine
        case .audio8:
            engine = audio8Engine
        case .zonos3:
            engine = zonos3Engine
        }
    }

    func speak(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let withoutBlockquotes = Utils.stripLeadingGreaterThan(trimmed)
        guard !withoutBlockquotes.isEmpty else { return }

        let beforeSanitize: String
        switch currentEngineType {
        case .qwen3, .audio8, .zonos3:
            beforeSanitize = Utils.prepareTextForLocalEngines(withoutBlockquotes)
        case .native:
            beforeSanitize = withoutBlockquotes
        }
        let sanitized = Utils.stripLeadingGreaterThanPrefix(Utils.sanitizeForSpeech(beforeSanitize))
        guard !sanitized.isEmpty else { return }

        let processedText = pronunciationManager.process(text: sanitized)
        let detectedLanguage = Utils.detectLanguage(text: processedText)

        engine.speak(text: processedText, language: detectedLanguage)
    }

    func stopSpeaking() {
        engine.stop()
    }

    /// Stops playback and shuts down any local Python TTS servers (Qwen3, Audio8, ZONOS3-Mini).
    func shutdown() {
        engine.stop()
        qwen3Engine.shutdown()
        audio8Engine.shutdown()
        zonos3Engine.shutdown()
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
        } catch {
            print("Failed to persist native preferred voices: \(error)")
        }
    }

    private static func loadPreferredNativeVoices() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: nativePreferredVoicesByLanguageDefaultsKey) else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}
