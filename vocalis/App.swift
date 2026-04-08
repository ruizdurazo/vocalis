// App.swift
import SwiftUI
import AVFoundation
import Accessibility
import KeyboardShortcuts // Add via Swift Package Manager: https://github.com/sindresorhus/KeyboardShortcuts

@main
struct vocalisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

extension KeyboardShortcuts.Name {
    static let speakSelectedText = Self("speakSelectedText", default: .init(.s, modifiers: [.command, .option]))
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var speechManager = SpeechManager()
    var textCaptureManager = TextCaptureManager()
    
    var settingsWindow: NSWindow?
    
    // KeyboardShortcuts callbacks can fire more than once depending on key-up ordering.
    // Debounce to avoid interrupting speech via a rapid second call.
    private var lastSpeakSelectedTextAt: CFAbsoluteTime = 0
    private let speakSelectedTextDebounceSeconds: CFAbsoluteTime = 0.35

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Set up menu bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.button?.title = "V"
        statusItem?.menu = createMenu()
        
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
    
    private func createMenu() -> NSMenu {
        let menu = NSMenu()
        
        let speakItem = NSMenuItem(title: "Speak Selected Text", action: #selector(speakSelectedText), keyEquivalent: "")
        speakItem.target = self
        speakItem.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Play")
        speakItem.setShortcut(for: .speakSelectedText)
        menu.addItem(speakItem)
        
        // Settings item
        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        // menu.addItem(NSMenuItem.separator())
        
        // Quit item
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        
        return menu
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
    
    @objc func openSettings() {
        if settingsWindow == nil {
            let settingsView = SettingsView(speechManager: speechManager)
                .frame(width: 560, height: 600)
            let hostingController = NSHostingController(rootView: settingsView)
            
            settingsWindow = NSWindow(contentViewController: hostingController)
            settingsWindow?.title = "Settings"
            settingsWindow?.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            settingsWindow?.minSize = NSSize(width: 480, height: 420)
            settingsWindow?.center()
            settingsWindow?.isReleasedWhenClosed = false
        }
        
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
