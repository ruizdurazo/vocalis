// App.swift
import SwiftUI
import AppKit
import AVFoundation
import Accessibility
import KeyboardShortcuts // Add via Swift Package Manager: https://github.com/sindresorhus/KeyboardShortcuts

@main
struct vocalisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        MenuBarExtra("V") {
            Button {
                appDelegate.speakSelectedText()
            } label: {
                Label("Speak Selected Text", systemImage: "play.fill")
            }
            .globalKeyboardShortcut(.speakSelectedText)

            SettingsLink {
                Label("Settings…", systemImage: "gearshape")
            }

            Divider()

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(
                speechManager: appDelegate.speechManager,
                launchAtLogin: appDelegate.launchAtLogin
            )
                .frame(minWidth: 480, minHeight: 420)
        }
        .defaultSize(width: 560, height: 600)
        .windowStyle(.titleBar)
    }
}

extension KeyboardShortcuts.Name {
    static let speakSelectedText = Self("speakSelectedText", default: .init(.s, modifiers: [.command, .option]))
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var speechManager = SpeechManager()
    var textCaptureManager = TextCaptureManager()
    let launchAtLogin = LaunchAtLoginManager()
    
    // KeyboardShortcuts callbacks can fire more than once depending on key-up ordering.
    // Debounce to avoid interrupting speech via a rapid second call.
    private var lastSpeakSelectedTextAt: CFAbsoluteTime = 0
    private let speakSelectedTextDebounceSeconds: CFAbsoluteTime = 0.35

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Register global hotkey handler
        KeyboardShortcuts.onKeyUp(for: .speakSelectedText) { [weak self] in
            self?.speakSelectedText()
        }
        
        // Request accessibility permissions if needed
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true]
        let accessEnabled = AXIsProcessTrustedWithOptions(options)
        if !accessEnabled {
            print("Accessibility access not enabled. Please grant in System Settings > Privacy & Security > Accessibility")
        }
    }
    
    @objc func speakSelectedText() {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastSpeakSelectedTextAt < speakSelectedTextDebounceSeconds {
            return
        }
        lastSpeakSelectedTextAt = now
        
        guard let text = textCaptureManager.getSelectedText() else {
            // No text selected: if currently speaking, stop playback
            if speechManager.isSpeaking {
                speechManager.stopSpeaking()
            }
            return
        }
        speechManager.speak(text: text)
    }
}
