import XCTest
@testable import Airwave

@MainActor
final class PresetActivationCoordinatorTests: XCTestCase {
    func testNewSelectionSupersedesOldSelectionAndCompletesBothSubscribers() throws {
        let root = try presetDirectory()
        let files = try ["First", "Last"].map {
            try writeWAV(to: root.appendingPathComponent("\($0).wav"), channels: 14)
        }
        let manager = HRIRManager(presetsDirectory: root.appendingPathComponent("library"), startWatcher: false)
        let imported = manager.importPresets(files, collisionPolicy: .reject).imported
        let first = try XCTUnwrap(imported.first)
        let last = try XCTUnwrap(imported.last)
        XCTAssertNotEqual(first.id, last.id)
        let done = expectation(description: "Both requests for the current selection completed")
        done.expectedFulfillmentCount = 2

        manager.activatePreset(first, targetSampleRate: 48_000, inputLayout: .stereo) { _ in
            XCTFail("Superseded selection was published")
        }
        for _ in 0..<2 {
            manager.activatePreset(last, targetSampleRate: 48_000, inputLayout: .stereo) { result in
                XCTAssertEqual(result, .success)
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(manager.activePreset?.id, last.id)
    }
}
