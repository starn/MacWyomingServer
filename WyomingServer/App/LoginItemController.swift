import Foundation
import Observation
import ServiceManagement

/// Open at login via `SMAppService.mainApp` (no helper).
/// The displayed state is always read back from the system, never cached by the app.
@MainActor
@Observable
final class LoginItemController {
    private(set) var status: SMAppService.Status = .notRegistered
    private(set) var errorMessage: String?

    init() {
        refresh()
    }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    /// Checkbox value: enabled, or waiting for the user's approval.
    var isRequested: Bool {
        status == .enabled || status == .requiresApproval
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = (enabled ? "Could not register: " : "Could not unregister: ") + error.localizedDescription
        }
        refresh()
    }

    var statusDescription: String {
        switch status {
        case .enabled: return "Enabled in System Settings"
        case .requiresApproval: return "Waiting for approval in System Settings > General > Login Items"
        case .notRegistered: return "Off"
        case .notFound: return "Not found: run the app from the Applications folder"
        @unknown default: return "Unknown state"
        }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
