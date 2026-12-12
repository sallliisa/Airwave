import XCTest
@testable import Airwave

@MainActor
final class EqualizerLibraryTests: XCTestCase {
    func testUpgradeSeedsNewPresetsWithoutOverwritingEditsOrRestoringDeletions() throws {
        let root = try presetDirectory()
        let files = try ["Deleted", "Edited", "New"].map { name in
            let url = root.appendingPathComponent("\(name).txt")
            try Data("Preamp: -1 dB".utf8).write(to: url)
            return url
        }
        func launch(_ files: [URL]) -> EqualizerManager {
            EqualizerManager(managedDirectory: root.appendingPathComponent("library"),
                             bundledPresetCatalog: .init(equalizerFiles: files), startWatcher: false)
        }
        let manager = launch(Array(files.prefix(2)))
        let deleted = try XCTUnwrap(manager.presets.first { $0.displayName == "Deleted" })
        let edited = try XCTUnwrap(manager.presets.first { $0.displayName == "Edited" })
        XCTAssertTrue(manager.delete(deleted))
        try Data("Preamp: -6 dB".utf8).write(to: edited.fileURL)

        let upgraded = launch(files)
        XCTAssertEqual(upgraded.presets.map(\.displayName), ["Edited", "New"])
        XCTAssertEqual(upgraded.preset(id: edited.id)?.definition.preampDB, -6)
    }

    func testPortableFolderRendersBothChannelsWithoutOriginalFiles() throws {
        let root = try presetDirectory()
        let source = root.appendingPathComponent("source", isDirectory: true)
        let filters = source.appendingPathComponent("filters", isDirectory: true)
        try writeWAV(to: filters.appendingPathComponent("Room IR.wav"), gain: 0.5)
        try Data("Include: filters/Room.txt".utf8).write(to: source.appendingPathComponent("config.txt"))
        try Data("# Calibration\nConvolution: \"Room IR.wav\"".utf8).write(to: filters.appendingPathComponent("Room.txt"))
        let directory = root.appendingPathComponent("library")
        let manager = EqualizerManager(managedDirectory: directory, startWatcher: false)
        let imported = try XCTUnwrap(manager.importPresets([source], collisionPolicy: .reject).imported.first)
        try FileManager.default.removeItem(at: source)

        let restored = EqualizerManager(managedDirectory: directory, startWatcher: false)
        let definition = try XCTUnwrap(restored.preset(id: imported.id)?.definition)
        let state = try ParametricEqualizerProcessor.prepare(definition: definition, sampleRate: 48_000)
        var left = [Float](repeating: 0, count: 4), right = left
        state.process(inputLeft: [0.5, 0, 0, 0], inputRight: [0, 0.25, 0, 0],
                      leftOutput: &left, rightOutput: &right, frameCount: 4)
        XCTAssertEqual(left, [0.25, 0, 0, 0])
        XCTAssertEqual(right, [0, 0.125, 0, 0])

        XCTAssertThrowsError(try restored.runtimeEffect.prepare(definition: definition, sampleRate: 96_000)) { error in
            XCTAssertEqual((error as? EqualizerAudioEffectError)?.filterLine, 2)
            XCTAssertTrue(error.localizedDescription.contains("Room IR.wav"))
        }
    }

    func testIncludesRejectCyclesAndEscapesButAllowLocalFilters() throws {
        let root = try presetDirectory()
        let source = root.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("linked"), withDestinationURL: root)
        try Data("Preamp: -3 dB".utf8).write(to: root.appendingPathComponent("Outside.txt"))
        let manager = EqualizerManager(managedDirectory: root.appendingPathComponent("library"), startWatcher: false)
        let config = source.appendingPathComponent("config.txt")
        let child = source.appendingPathComponent("Child.txt")
        try Data("Include: config.txt".utf8).write(to: child)
        for path in ["Child.txt", "../Outside.txt", "linked/Outside.txt", "Missing.txt"] {
            try Data("Include: \(path)".utf8).write(to: config)
            XCTAssertEqual(manager.importPresets([source], collisionPolicy: .reject).failures.count, 1, path)
        }
        XCTAssertTrue(manager.presets.isEmpty)
        try Data("Device: Headphones\nInclude: Child.txt".utf8).write(to: config)
        try Data("Device: all\nPreamp: -6 dB".utf8).write(to: child)
        let preset = try XCTUnwrap(manager.importPresets([source], collisionPolicy: .reject).imported.first)
        let program = try XCTUnwrap(preset.definition.program)
        for (name, gain) in [("Speakers", 0.0), ("Headphones", -6.0)] {
            let context = EqualizerConfigContext(sampleRate: 48_000, inputChannelCount: 2, deviceName: name, deviceUID: name)
            XCTAssertEqual(try program.resolve(context: context).preampDB, gain)
        }
    }

    func testManifestWriteFailureRestoresPreviousPresetAfterReplaceAndDelete() throws {
        let root = try presetDirectory()
        let source = root.appendingPathComponent("Curve.txt")
        let directory = root.appendingPathComponent("library")
        let manager = EqualizerManager(managedDirectory: directory, startWatcher: false)
        let original = Data("Preamp: -1 dB".utf8)
        try original.write(to: source)
        let preset = try XCTUnwrap(manager.importPresets([source], collisionPolicy: .reject).imported.first)
        let manifest = directory.appendingPathComponent("manifest.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        try Data("Preamp: -4 dB".utf8).write(to: source)

        XCTAssertEqual(manager.importPresets([source], collisionPolicy: .replace).failures.count, 1)
        XCTAssertEqual(try Data(contentsOf: preset.fileURL), original)
        XCTAssertFalse(manager.delete(preset))
        XCTAssertEqual(try Data(contentsOf: preset.fileURL), original)
        XCTAssertEqual(manager.preset(id: preset.id)?.definition.preampDB, -1)
    }
}
