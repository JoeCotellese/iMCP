// ABOUTME: Unit tests for LaunchAtLogin, the model behind the Settings > General "Launch at Login" toggle (#56).
// ABOUTME: Drives it with a fake login item service in place of SMAppService.mainApp.

import ServiceManagement
import Testing

final class FakeLoginItemService: LoginItemService {
    var status: SMAppService.Status
    var statusAfterRegister: SMAppService.Status = .enabled
    var registerError: Error?
    var unregisterError: Error?
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0

    init(status: SMAppService.Status) {
        self.status = status
    }

    func register() throws {
        registerCalls += 1
        if let registerError { throw registerError }
        status = statusAfterRegister
    }

    func unregister() throws {
        unregisterCalls += 1
        if let unregisterError { throw unregisterError }
        status = .notRegistered
    }
}

struct FakeError: LocalizedError {
    var errorDescription: String? { "Operation not permitted" }
}

@MainActor @Suite struct LaunchAtLoginTests {
    @Test func testFreshInstallIsOff() {
        let model = LaunchAtLogin(service: FakeLoginItemService(status: .notRegistered))
        #expect(!model.isEnabled)
        #expect(!model.needsApproval)
        #expect(model.errorMessage == nil)
    }

    @Test func testTurningOnRegisters() {
        let service = FakeLoginItemService(status: .notRegistered)
        let model = LaunchAtLogin(service: service)
        model.setEnabled(true)
        #expect(service.registerCalls == 1)
        #expect(model.isEnabled)
    }

    @Test func testTurningOffUnregisters() {
        let service = FakeLoginItemService(status: .enabled)
        let model = LaunchAtLogin(service: service)
        model.setEnabled(false)
        #expect(service.unregisterCalls == 1)
        #expect(!model.isEnabled)
    }

    @Test func testRefreshPicksUpChangeMadeInSystemSettings() {
        let service = FakeLoginItemService(status: .enabled)
        let model = LaunchAtLogin(service: service)
        service.status = .notRegistered
        model.refresh()
        #expect(!model.isEnabled)
    }

    @Test func testRequiresApprovalShowsAsOnAndNeedsApproval() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.statusAfterRegister = .requiresApproval
        let model = LaunchAtLogin(service: service)
        model.setEnabled(true)
        #expect(model.isEnabled)
        #expect(model.needsApproval)
    }

    @Test func testRegisterFailureLeavesToggleOffAndReportsError() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.registerError = FakeError()
        let model = LaunchAtLogin(service: service)
        model.setEnabled(true)
        #expect(!model.isEnabled)
        #expect(model.errorMessage == "Operation not permitted")
    }

    @Test func testUnregisterFailureLeavesToggleOnAndReportsError() {
        let service = FakeLoginItemService(status: .enabled)
        service.unregisterError = FakeError()
        let model = LaunchAtLogin(service: service)
        model.setEnabled(false)
        #expect(model.isEnabled)
        #expect(model.errorMessage != nil)
    }

    @Test func testSuccessfulChangeClearsEarlierError() {
        let service = FakeLoginItemService(status: .notRegistered)
        service.registerError = FakeError()
        let model = LaunchAtLogin(service: service)
        model.setEnabled(true)
        service.registerError = nil
        model.setEnabled(true)
        #expect(model.isEnabled)
        #expect(model.errorMessage == nil)
    }
}
