import ServiceManagement
import XCTest
@testable import Airwave3

@MainActor
final class AppLifecycleTests: XCTestCase {
    func testLoginStaysHiddenUntilManualOpen() {
        var route = HostLaunchRouting()
        XCTAssertNil(route.receive(.login, setupComplete: false))
        XCTAssertNil(route.finishLaunching(setupComplete: false))
        XCTAssertEqual(route.receive(.manual, setupComplete: false), .setup)
        XCTAssertEqual(route.receive(.manual, setupComplete: true), .effects)
    }

    func testLoginIsEnabledOnFirstRunAndRemainsOffIfTheUserDisablesIt() throws {
        let defaults = try isolatedDefaults()
        let service = LoginItemStub()
        let shell = ShellModel(defaults: defaults, loginItem: service)
        shell.applyInitialLoginPreference()
        XCTAssertEqual(service.status, .enabled)
        XCTAssertTrue(shell.launchesAtLogin)

        shell.setLaunchAtLogin(false)
        XCTAssertEqual(service.status, .notRegistered)

        let reopened = ShellModel(defaults: defaults, loginItem: service)
        reopened.applyInitialLoginPreference()
        XCTAssertFalse(reopened.launchesAtLogin)
        XCTAssertEqual(service.status, .notRegistered)
    }
}

@MainActor
final class LoginItemStub: HostLoginItem {
    var status = SMAppService.Status.notRegistered
    func register() throws { status = .enabled }
    func unregister() throws { status = .notRegistered }
}
