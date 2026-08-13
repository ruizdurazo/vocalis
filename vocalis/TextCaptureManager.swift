// TextCaptureManager.swift
import Foundation
import ApplicationServices
import AppKit

class TextCaptureManager {
    
    func getSelectedText() -> String? {
        // 1. Try Accessibility API first
        // This is preferred as it doesn't interfere with the clipboard
        if let text = getAccessibilitySelectedText(), !text.isEmpty {
            return text
        }
        
        // 2. Fallback to Clipboard Copy
        // Some apps (like Electron apps, Figma, VS Code) don't expose selection via Accessibility API
        // correctly. In these cases, we simulate Cmd+C to capture the text.
        print("Accessibility text retrieval failed, falling back to clipboard...")
        return getClipboardSelectedText()
    }

    private func getAccessibilitySelectedText() -> String? {
        let systemWideElement = AXUIElementCreateSystemWide()

        var focusedApp: CFTypeRef?
        let appError = AXUIElementCopyAttributeValue(systemWideElement, kAXFocusedApplicationAttribute as CFString, &focusedApp)
        
        guard appError == .success else {
            return nil
        }
        guard let focusedAppElement = axUIElement(from: focusedApp) else {
            return nil
        }

        var focusedElement: CFTypeRef?
        let elemError = AXUIElementCopyAttributeValue(focusedAppElement, kAXFocusedUIElementAttribute as CFString, &focusedElement)

        guard elemError == .success, let focusedUIElement = axUIElement(from: focusedElement) else {
            // print("Error getting focused element: \(elemError.rawValue)")
            return nil
        }

        var selectedTextValue: CFTypeRef?
        let textError = AXUIElementCopyAttributeValue(focusedUIElement, kAXSelectedTextAttribute as CFString, &selectedTextValue)
        
        if textError == .success, let text = selectedTextValue as? String {
            return text
        }
        
        return nil
    }
    
    private func axUIElement(from value: CFTypeRef?) -> AXUIElement? {
        guard let value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
    
    private func getClipboardSelectedText() -> String? {
        let pasteboard = NSPasteboard.general
        let oldChangeCount = pasteboard.changeCount
        
        // Save old items to restore them later? 
        // For a simple utility, overwriting the clipboard is a common accepted side effect of "Speak Selection" tools 
        // if they can't get it via accessibility. 
        // However, we can try to be nice.
        
        // Simulate Cmd+C
        let source = CGEventSource(stateID: .hidSystemState)
        let kVK_ANSI_C: CGKeyCode = 0x08 // 'C' key code
        
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: kVK_ANSI_C, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: kVK_ANSI_C, keyDown: false) else {
            return nil
        }
        
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        
        // Post events
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        
        // Wait for clipboard to update (max ~500ms)
        var attempts = 0
        while pasteboard.changeCount == oldChangeCount && attempts < 10 {
            usleep(50000) // 50ms wait
            attempts += 1
        }
        
        if pasteboard.changeCount != oldChangeCount {
            return pasteboard.string(forType: .string)
        }
        
        return nil
    }
}
