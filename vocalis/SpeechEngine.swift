import Foundation
import AVFoundation

enum TTSEngineType: String, CaseIterable, Identifiable {
    case native = "Native (macOS)"
    case omnivoice = "OmniVoice (Local)"

    static var enabledCases: [TTSEngineType] {
        [.native, .omnivoice]
    }

    var id: String { self.rawValue }
}

protocol SpeechEngine: AnyObject {
    var isSpeaking: Bool { get }
    func speak(text: String, language: String?)
    func stop()
}
