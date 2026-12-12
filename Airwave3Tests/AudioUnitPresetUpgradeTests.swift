import AudioToolbox
import XCTest
@testable import Airwave3

@MainActor final class UpgradeTests: HostTestCase {
    private lazy var library = PresetMigrationStore(url: root.appending(path: "staged.plist"))

    func testRetryImportsMissingProfilesOnceAndBypassesMissingPresets() throws {
        let folder = root.appending(path: "Equalizer Presets")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let id = UUID(), eq = Data("Preamp: -4 dB".utf8)
        let manifest = #"{"presets":[{}, {"id":"\#(id)","displayName":"Desk","filename":"Desk.txt"}]}"#
        try Data(manifest.utf8).write(to: folder.appending(path: "manifest.json"))
        try eq.write(to: folder.appending(path: "Desk.txt"))
        func migrate(_ json: String) throws -> Bool {
            try LegacyAirwaveUpgrade.migrate(defaults: defaults, store: profiles, presetLibrary: library) {
                .init(preferences: [LegacyAirwaveUpgrade.profilesKey: Data(json.utf8)], library: root)
            }
        }
        XCTAssertThrowsError(try migrate("corrupt"))
        let existing = DeviceProfile(name: "Customized", slots: [])
        try profiles.save(["offline": existing])
        XCTAssertTrue(try migrate("""
        {"schemaVersion":1,"profiles":[
          {"deviceUID":"speakers","deviceName":"Speakers","outputChannels":{"left":4,"right":3},
           "hrirPresetID":"\(UUID())","equalizerPresetID":"\(id)"},
          {"deviceUID":"offline","deviceName":"Old"}]}
        """))
        let saved = try profiles.load(), profile = try XCTUnwrap(saved["speakers"])
        XCTAssertEqual(saved["offline"], existing)
        XCTAssertEqual(profile.outputChannels, .init(left: 4, right: 3))
        XCTAssertEqual(profile.slots.map(\.component), [.airwaveSpatial, .airwaveEqualizer])
        XCTAssertEqual(profile.slots.first?.isBypassed, true)
        XCTAssertNotNil(profile.slots.first?.migrationIssue)
        let state = try PlistFile.dictionary(XCTUnwrap(profile.slots.last?.state))
        XCTAssertEqual(try EqualizerAUState(state).preset?.data, eq)
        XCTAssertFalse(try migrate("corrupt"))
    }

    func testRetrySkipsDeletedImportsAndPreservesNameConflicts() async throws {
        let unit = try PresetUnit(componentDescription: ComponentID.airwaveSpatial.description)
        try library.mergeLegacy([("Desk", "room"), ("Later", "stage"), ("Speakers", "neutral")].map { name, preset in
            .init(id: UUID(), component: .airwaveSpatial, name: name,
                  state: try PlistFile.encode(["AirwaveSpatial.bundledPreset": preset]))
        })
        do {
            try await AudioUnitPresetUpgrade.migrate(from: library, defaults: defaults) { _ in unit }
            XCTFail("The failed save must be retried")
        } catch CocoaError.fileWriteNoPermission {}
        XCTAssertEqual(unit.saved, ["Desk": "neutral", "Desk (2)": "room", "Speakers": "neutral"])
        unit.saved["Speakers"] = nil
        unit.rejectLater = false
        try await AudioUnitPresetUpgrade.migrate(from: library, defaults: defaults) { _ in unit }
        XCTAssertEqual(unit.saved, ["Desk": "neutral", "Desk (2)": "room", "Later": "stage"])
    }
}

private final class PresetUnit: AUAudioUnit {
    var saved = ["Desk": "neutral"], rejectLater = true
    private var state: [String: Any]?
    override var supportsUserPresets: Bool { true }
    override var fullStateForDocument: [String: Any]? {
        get { state }
        set { state = newValue }
    }
    override var userPresets: [AUAudioUnitPreset] {
        saved.keys.map { name in
            let preset = AUAudioUnitPreset()
            preset.name = name
            return preset
        }
    }
    override func saveUserPreset(_ preset: AUAudioUnitPreset) throws {
        if rejectLater && preset.name == "Later" { throw CocoaError(.fileWriteNoPermission) }
        saved[preset.name] = state?["AirwaveSpatial.bundledPreset"] as? String
    }
    override func presetState(for preset: AUAudioUnitPreset) throws -> [String: Any] {
        ["AirwaveSpatial.bundledPreset": try XCTUnwrap(saved[preset.name])]
    }
}
