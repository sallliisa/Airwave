import XCTest
@testable import Airwave

@MainActor
final class ProductSurfaceTests: XCTestCase {
    func testSetupPersistsCompletionButNeverRestoresAStaleCaptureFailure() throws {
        let suite = "Airwave.Setup.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let device = profileDevice(id: 1, uid: "dac", name: "Headphones")
        let runtime = AudioRuntimeState(status: .inactive, currentOutput: device)
        let setup = OnboardingViewModel(runtime: runtime, defaults: defaults)
        XCTAssertFalse(setup.complete(allowingUnknownCapture: false))
        runtime.setCaptureAccess(.verified)
        XCTAssertTrue(setup.complete(allowingUnknownCapture: false))

        defaults.set("Old failure", forKey: "Airwave.OnboardingV2.CaptureFailure")
        runtime.setCaptureAccess(.unverified)
        let reopened = OnboardingViewModel(runtime: runtime, defaults: defaults)
        XCTAssertTrue(reopened.isComplete)
        XCTAssertTrue(reopened.canComplete(allowingUnknownCapture: true))
        XCTAssertNil(defaults.object(forKey: "Airwave.OnboardingV2.CaptureFailure"))
        for failure in [AudioRuntimeState.CaptureAccess.permissionRequired, .failed(reason: "Timed out")] {
            runtime.setCaptureAccess(failure)
            XCTAssertNotNil(reopened.captureFailureGuidance)
            XCTAssertFalse(reopened.canComplete(allowingUnknownCapture: true))
        }
        runtime.setCaptureAccess(.checking)
        XCTAssertNil(reopened.captureFailureGuidance)
        XCTAssertFalse(reopened.canComplete(allowingUnknownCapture: true))
    }
}
