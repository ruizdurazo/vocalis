import AVFoundation

class NativeSpeechEngine: NSObject, SpeechEngine, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    var selectedVoice: AVSpeechSynthesisVoice? = AVSpeechSynthesisVoice(language: "en-US")
    /// Preferred voice per *base* language code (e.g. "en", "es", "de"), stored as AVSpeechSynthesisVoice.identifier.
    /// This avoids relying on region-specific BCP-47 strings during language detection.
    var preferredVoiceIdentifierByLanguageCode: [String: String] = [:]
    var speechRate: Float = AVSpeechUtteranceDefaultSpeechRate
    
    /// Default voice names per language code. The app will try to find the best quality version of these voices.
    let defaultVoiceNamesByLanguage: [String: String] = [
        "en": "Zoe",
        "de": "Anna",
        "es": "Paulina",
        "fr": "Audrey",
        "it": "Emma",
        "pt": "Luciana",
        "ja": "Kyoko",
        "ko": "Yuna",
        "zh": "Tingting",
        "ru": "Milena",
        "ar": "Maged",
        "nl": "Xander",
        "sv": "Alva",
        "da": "Sara",
        "fi": "Satu",
        "no": "Nora",
        "pl": "Zosia",
        "tr": "Yelda",
    ]
    
    var isSpeaking: Bool {
        return synthesizer.isSpeaking
    }
    
    override init() {
        super.init()
        synthesizer.delegate = self
    }
    
    func speak(text: String, language: String?) {
        stop()
        
        let chunks = Utils.chunkText(text: text)
        for chunk in chunks {
            let utterance = AVSpeechUtterance(string: chunk)
            
            let chunkLang = language ?? Utils.detectLanguage(text: chunk)
            utterance.voice = resolveVoice(for: chunkLang)
            utterance.rate = speechRate
            synthesizer.speak(utterance)
        }
    }
    
    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }
    
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        // Handle completion if needed
    }

    private func resolveVoice(for languageCode: String?) -> AVSpeechSynthesisVoice? {
        let allVoices = AVSpeechSynthesisVoice.speechVoices()
        let baseLanguageCode = languageCode?.components(separatedBy: "-").first
        
        // 1) User-preferred voice for this (base) language code
        if let baseLanguageCode, let preferredId = preferredVoiceIdentifierByLanguageCode[baseLanguageCode] {
            if let preferred = allVoices.first(where: { $0.identifier == preferredId }) {
                return preferred
            }
        }

        // 2) Try to find the default voice for this language (prefer premium > enhanced > default)
        if let baseLanguageCode, let defaultVoiceName = defaultVoiceNamesByLanguage[baseLanguageCode] {
            let matchingVoices = allVoices.filter { voice in
                let matchesLanguage = voice.language.hasPrefix(baseLanguageCode)
                let matchesName = voice.name == defaultVoiceName
                return matchesLanguage && matchesName
            }
            // Sort by quality: premium > enhanced > default
            if let bestMatch = matchingVoices.sorted(by: { $0.quality.rawValue > $1.quality.rawValue }).first {
                return bestMatch
            }
        }

        // 3) Best available voice matching the base language code (prefer premium > enhanced > default)
        if let baseLanguageCode {
            let candidates = allVoices.filter { voice in
                voice.language.hasPrefix(baseLanguageCode)
            }
            if let best = candidates.sorted(by: { lhs, rhs in
                // Sort by quality first (premium > enhanced > default)
                if lhs.quality.rawValue != rhs.quality.rawValue { return lhs.quality.rawValue > rhs.quality.rawValue }
                if lhs.language != rhs.language { return lhs.language < rhs.language }
                return lhs.name < rhs.name
            }).first {
                return best
            }
        }

        // 4) User-selected fallback voice (legacy single picker)
        if let selectedVoice { return selectedVoice }

        // 5) Default fallback to English, then any available voice
        return AVSpeechSynthesisVoice(language: "en-US") ?? allVoices.first
    }
}

