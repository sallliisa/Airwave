import AudioToolbox
import AVFoundation
import XCTest

final class SpatialAUCompatibilityTests: XCTestCase {
    private let sampleRate = 48_000.0

    func testReleasedWAVStatePreservesSurroundWithoutBlockLatency() throws {
        let cases: [(layout: AudioChannelLayoutTag, firstLeftSample: Float)] = [
            (kAudioChannelLayoutTag_MPEG_5_1_A, 0.3125),
            (kAudioChannelLayoutTag_DiscreteInOrder | 6, 0.40625)
        ]
        for (tag, firstLeftSample) in cases {
            let unit = try makeUnit()
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
            let wav = impulseResponse
            unit.fullStateForDocument = [
                "AirwaveSpatial.presetName": "Legacy imported surround",
                "AirwaveSpatial.impulseResponse": wav,
                "AirwaveSpatial.bypass": false
            ]
            try configure(unit, inputFormat: format)
            defer { unit.deallocateRenderResources() }

            let result = try renderImpulse(unit, impulses: [0, 0, 0, 0, 0.5, 0.25])
            XCTAssertEqual(unit.latency, 0)
            XCTAssertEqual(result.left[0], firstLeftSample, accuracy: 0.00001)
            XCTAssertEqual(result.right[0], 0.25, accuracy: 0.00001)
            XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.impulseResponse"] as? Data, wav)
            XCTAssertEqual(unit.fullStateForDocument?["AirwaveSpatial.presetName"] as? String, "Legacy imported surround")

            unit.reset()
            unit.shouldBypassEffect = true
            let bypass = try renderImpulse(unit, impulses: [0, 0, 0, 0, 0.5, 0.25])
            XCTAssertEqual(bypass.left[0], 0.25, accuracy: 0.00001)
            XCTAssertEqual(bypass.right[0], 0.125, accuracy: 0.00001)
        }
    }

    func testBundledRoomAndStageRenderAndRestoreByName() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        var signatures: [[Float]] = []
        for name in ["neutral", "room", "stage"] {
            let first = try makeUnit()
            first.fullStateForDocument = ["AirwaveSpatial.bundledPreset": name]
            let state = try XCTUnwrap(first.fullStateForDocument)
            XCTAssertEqual(state["AirwaveSpatial.bundledPreset"] as? String, name)

            let restored = try makeUnit()
            restored.fullStateForDocument = state
            try configure(restored, inputFormat: format)
            defer { restored.deallocateRenderResources() }

            let response = try renderImpulse(restored, impulses: [0.5, 0], frames: 2048)
            let stereo = response.left + response.right
            XCTAssertTrue(stereo.allSatisfy(\.isFinite))
            XCTAssertTrue(stereo.contains { abs($0) > 0.00001 })
            for previous in signatures {
                XCTAssertTrue(zip(stereo, previous).contains { abs($0 - $1) > 0.00001 },
                              "\(name) should render its own response")
            }
            signatures.append(stereo)
        }
    }

    func testImportedPresetIsAvailableToAnotherUnitAndKeepsItsBypass() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeUserPresetStore(effect: "Spatial", root: root)
        let source = root.appending(path: "My room.wav")
        let wav = impulseResponse
        try wav.write(to: source)

        let importer = try makeUnit(presetStore: store)
        try importer.importPreset(from: source)
        try FileManager.default.removeItem(at: source)

        let other = try makeUnit(presetStore: store)
        other.shouldBypassEffect = true
        let preset = try XCTUnwrap(other.userPresets.first { $0.name == "My room" })
        XCTAssertEqual(try other.presetState(for: preset)["AirwaveSpatial.impulseResponse"] as? Data, wav)
        other.currentPreset = preset
        XCTAssertTrue(other.shouldBypassEffect)
        XCTAssertEqual(other.fullStateForDocument?["AirwaveSpatial.impulseResponse"] as? Data, wav)
    }

    private func makeUnit(presetStore: NativeUserPresetStore? = nil) throws -> AirwaveSpatialAudioUnit {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: 0x4177_7370,
            componentManufacturer: 0x4177_7665, componentFlags: 0, componentFlagsMask: 0
        )
        if let presetStore { return try AirwaveSpatialAudioUnit(componentDescription: description, presetStore: presetStore) }
        return try AirwaveSpatialAudioUnit(componentDescription: description)
    }

    private func renderImpulse(_ unit: AUAudioUnit, impulses: [Float], frames: Int = 17) throws -> (left: [Float], right: [Float]) {
        try render(unit, channels: impulses.map { [$0] + Array(repeating: 0, count: frames - 1) })
    }

    // Distinct side and rear gains distinguish labelled 5.1 from count-only routing.
    private let impulseResponse = wave([0.125, 0.0625, 0.5, 0.25, 0.75, 0.125, 0.5], channels: 7, frames: 2)
}
