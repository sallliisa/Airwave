import XCTest
@testable import Airwave

@MainActor
final class PresetLibraryCoordinatorTests: XCTestCase {
    func testConflictingBatchPreservesRejectedFilesAndReplacesOnlyWhenRequested() async throws {
        let root = try presetDirectory()
        let manager = EqualizerManager(managedDirectory: root.appendingPathComponent("library"), startWatcher: false)
        let coordinator = PresetLibraryCoordinator(manager: manager, configuration: .equalizer)
        let source = root.appendingPathComponent("Curve.txt")
        let invalid = root.appendingPathComponent("Broken.txt")
        try Data("Preamp: -2 dB".utf8).write(to: source)
        try Data("Not a filter".utf8).write(to: invalid)
        coordinator.receive([source])
        await coordinator.waitForIdle()
        let original = try XCTUnwrap(manager.presets.first)
        try Data("Preamp: -5 dB".utf8).write(to: source)

        for action in [PresetLibraryConflictResolution.cancel, .keepExisting, .replace] {
            coordinator.receive([source, invalid])
            await coordinator.waitForIdle()
            XCTAssertEqual(coordinator.conflicts, [source])
            coordinator.resolveConflicts(action)
            await coordinator.waitForIdle()
            XCTAssertTrue(coordinator.message?.text.contains("Broken.txt") == true)
            XCTAssertEqual(manager.presets.map(\.id), [original.id])
            XCTAssertEqual(manager.presets.first?.definition.preampDB, action == .replace ? -5 : -2)
        }

        let deletion = manager.libraryDeletion(for: original)
        XCTAssertFalse(coordinator.delete(deletion, decision: .cancel))
        XCTAssertEqual(manager.presets.count, 1)
        XCTAssertTrue(coordinator.delete(deletion, decision: .confirm))
        XCTAssertTrue(manager.presets.isEmpty)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "Preamp: -5 dB")
    }
}
