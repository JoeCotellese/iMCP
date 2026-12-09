// ABOUTME: Model for the opt-in "Launch at Login" setting, backed by SMAppService.mainApp (#56).
// ABOUTME: Keeps no stored preference; the login item's real status is the source of truth.

import Combine
import ServiceManagement

/// The slice of SMAppService that LaunchAtLogin uses, so tests can substitute a fake.
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

@MainActor
final class LaunchAtLogin: ObservableObject {
    @Published private(set) var status: SMAppService.Status
    @Published private(set) var errorMessage: String?

    private let service: LoginItemService

    init(service: LoginItemService = SMAppService.mainApp) {
        self.service = service
        self.status = service.status
    }

    /// On when registered, including while macOS waits for the user to approve the item.
    var isEnabled: Bool { status == .enabled || status == .requiresApproval }

    var needsApproval: Bool { status == .requiresApproval }

    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    /// Re-reads the login item's status, picking up changes made in System Settings.
    func refresh() {
        status = service.status
    }
}
