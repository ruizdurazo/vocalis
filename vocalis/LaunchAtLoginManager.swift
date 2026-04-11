import AppKit
import Combine
import ServiceManagement

/// Registers the main app as a login item using `SMAppService.mainApp`.
final class LaunchAtLoginManager: ObservableObject {
    @Published private(set) var status: SMAppService.Status

    @Published private(set) var lastErrorMessage: String?

    init() {
        status = SMAppService.mainApp.status
    }

    /// Whether launch-at-login is active or awaiting user approval in System Settings.
    var isLaunchAtLoginOn: Bool {
        switch status {
        case .enabled, .requiresApproval:
            true
        default:
            false
        }
    }

    var needsUserApproval: Bool {
        status == .requiresApproval
    }

    func refreshStatus() {
        let newStatus = SMAppService.mainApp.status
        if Thread.isMainThread {
            status = newStatus
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.status = newStatus
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        lastErrorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        refreshStatus()
    }

    func openLoginItemsSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
