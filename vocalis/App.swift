// App.swift
import SwiftUI
import AppKit
import AVFoundation
import Accessibility
import KeyboardShortcuts // Add via Swift Package Manager: https://github.com/sindresorhus/KeyboardShortcuts

/// With `LSUIElement`, windows do not come forward unless the app is explicitly activated.
enum VocalisForegroundActivation {
    static func activateAndOrderKeyWindowFront() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            NSApplication.shared.activate(ignoringOtherApps: true)
            NSApplication.shared.keyWindow?.makeKeyAndOrderFront(nil)
        }
    }
}

private struct VocalisMenuBarExtraContent: View {
    @Environment(\.openSettings) private var openSettings
    let appDelegate: AppDelegate

    var body: some View {
        Button {
            appDelegate.speakSelectedText()
        } label: {
            Label("Speak Selected Text", systemImage: "play.fill")
        }
        .globalKeyboardShortcut(.speakSelectedText)

        Button {
            openSettings()
            VocalisForegroundActivation.activateAndOrderKeyWindowFront()
        } label: {
            Label("Settings…", systemImage: "gearshape")
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        Button("Quit") {
            appDelegate.quitApplication()
        }
        .keyboardShortcut("q", modifiers: .command)
    }
}

@main
struct vocalisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        MenuBarExtra {
            VocalisMenuBarExtraContent(appDelegate: appDelegate)
        } label: {
            Image("MenuBarIcon")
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

    private var hasShutdownServers = false

    // KeyboardShortcuts callbacks can fire more than once depending on key-up ordering.
    // Debounce to avoid interrupting speech via a rapid second call.
    private var lastSpeakSelectedTextAt: CFAbsoluteTime = 0
    private let speakSelectedTextDebounceSeconds: CFAbsoluteTime = 0.35

    func quitApplication() {
        shutdownServersIfNeeded()
        NSApplication.shared.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdownServersIfNeeded()
    }

    private func shutdownServersIfNeeded() {
        guard !hasShutdownServers else { return }
        hasShutdownServers = true
        speechManager.shutdown()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableSuddenTermination()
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
