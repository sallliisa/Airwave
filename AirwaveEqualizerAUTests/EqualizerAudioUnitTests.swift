import AudioToolbox
import AVFoundation
import XCTest

final class EqualizerAudioUnitTests: XCTestCase {
    private static let component = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x45714150,
        componentManufacturer: 0x536e6866,
        componentFlags: 0,
        componentFlagsMask: 0
    )

    func testEmptyPresetAndNativeBypassCopySamplesWithoutArithmetic() throws {
        let unit = try EqualizerAudioUnit(componentDescription: Self.component)
        try configure(unit)
        defer { unit.deallocateRenderResources() }
        let left: [Float] = [1.5, -0.0, -2, Float(bitPattern: 0x7f800001)]
        let right = Array(left.reversed())

        let output = try render(unit, channels: [left, right])
        XCTAssertEqual(output.left.map(\.bitPattern), left.map(\.bitPattern))
        XCTAssertEqual(output.right.map(\.bitPattern), right.map(\.bitPattern))

        unit.shouldBypassEffect = true
        unit.reset()
        try unit.applyPreset(name: "Boost", text: "Preamp: 6 dB")
        let bypassed = try render(unit, channels: [left, right], timestamp: Double(left.count))
        XCTAssertEqual(bypassed.left.map(\.bitPattern), left.map(\.bitPattern))
        XCTAssertEqual(bypassed.right.map(\.bitPattern), right.map(\.bitPattern))
    }

    func testPortableFolderAndOutputContextRenderLikeAirwave2() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let filters = source.appendingPathComponent("filters")
        try FileManager.default.createDirectory(at: filters, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        try Data("""
        Device: Studio
        If: inputChannelCount == 6
        Include: filters/Room.txt
        EndIf:
        """.utf8).write(to: source.appendingPathComponent("config.txt"))
        try Data("""
        Channel: L
        Preamp: -6.020599913 dB
        Channel: all
        Copy: L=R R=L
        Delay: 1 samples
        Convolution: "Room IR.wav"
        """.utf8).write(to: filters.appendingPathComponent("Room.txt"))
        try wave([0, 0.25, 0.5, 0], frames: 4).write(to: filters.appendingPathComponent("Room IR.wav"))

        let first = try EqualizerAudioUnit(componentDescription: Self.component)
        try first.importPreset(from: source)
        let context = EqualizerAUState.OutputContext(deviceName: "Studio", deviceUID: "interface", inputChannelCount: 6)
        let state = EqualizerAUState.settingOutputContext(context, in: first.fullStateForDocument)
        let savedState = try roundtrip(state)
        try FileManager.default.removeItem(at: source)

        let restored = try EqualizerAudioUnit(componentDescription: Self.component)
        restored.fullStateForDocument = savedState
        try configure(restored)
        defer { restored.deallocateRenderResources() }
        let inputLeft: [Float] = [0.75, 0, 0, 0]
        let inputRight: [Float] = [0.25, 0, 0, 0]
        let output = try render(restored, channels: [inputLeft, inputRight])
        XCTAssertEqual(output.left, [0, 0, 0.125, 0])
        XCTAssertEqual(output.right, [0, 0.09375, 0, 0])

        let otherOutput = try EqualizerAudioUnit(componentDescription: Self.component)
        let otherContext = EqualizerAUState.OutputContext(deviceName: "Speakers", deviceUID: "speakers", inputChannelCount: 6)
        otherOutput.fullStateForDocument = EqualizerAUState.settingOutputContext(otherContext, in: savedState)
        try configure(otherOutput)
        defer { otherOutput.deallocateRenderResources() }
        let unaffected = try render(otherOutput, channels: [inputLeft, inputRight])
        XCTAssertEqual(unaffected.left, inputLeft)
        XCTAssertEqual(unaffected.right, inputRight)
        XCTAssertEqual(try render(restored, channels: [inputLeft, inputRight], timestamp: 4).left, output.left)
    }

    func testRestoresStandaloneVersionOneTextWithInlineComments() throws {
        let text = "Preamp: -6.020599913 dB # Existing standalone Equalizer preset"
        let restored = try EqualizerAudioUnit(componentDescription: Self.component)
        restored.fullStateForDocument = try roundtrip([
            "Equalizer.version": 1,
            "Equalizer.presetName": "Earlier preset",
            "Equalizer.presetText": text,
            "Equalizer.bypass": true
        ])
        XCTAssertEqual(restored.preset?.name, "Earlier preset")
        let state = try XCTUnwrap(restored.fullStateForDocument)
        XCTAssertEqual(state["Equalizer.presetText"] as? String, text)
        try configure(restored)
        defer { restored.deallocateRenderResources() }
        let samples = [Float](repeating: 1, count: 1_024)
        XCTAssertEqual(try render(restored, channels: [samples, samples]).left.last, 1)
        restored.shouldBypassEffect = false
        XCTAssertEqual(try render(restored, channels: [samples, samples], timestamp: 1_024).left.last, 0.5)
    }

    func testCustomIIRAndTimedChannelDelayFollowTheHostRate() throws {
        let config = """
        Channel: R
        Filter: ON IIR Order 1 Coefficients 0.25 0 0.5 -0.25
        Delay: 0.03125 ms
        """
        for (rate, delay) in [(48_000.0, 2), (96_000.0, 3)] {
            let unit = try EqualizerAudioUnit(componentDescription: Self.component)
            try unit.applyPreset(name: "Right channel", text: config)
            try configure(unit, sampleRate: rate)
            defer { unit.deallocateRenderResources() }
            let start = try render(unit, channels: [[0.25, 0], [1, 0]])
            let remainder = try render(unit, channels: [[0, 0, 0, 0, 0], [0, 0, 0, 0, 0]], timestamp: 2)
            XCTAssertEqual(start.left + remainder.left, [0.25, 0, 0, 0, 0, 0, 0])
            let right = start.right + remainder.right
            XCTAssertEqual(Array(right.prefix(delay)), Array(repeating: 0, count: delay))
            XCTAssertEqual(Array(right[delay..<(delay + 4)]), [0.5, 0.25, 0.125, 0.0625])
        }
    }

    func testInvalidReplacementKeepsWorkingPresetAndResponse() throws {
        let unit = try EqualizerAudioUnit(componentDescription: Self.component)
        try unit.applyPreset(name: "Good", text: "Preamp: -6 dB\nFilter 1: ON PK Fc 1000 Hz Gain 6 dB Q 1")
        try configure(unit)
        defer { unit.deallocateRenderResources() }

        XCTAssertThrowsError(try unit.applyPreset(name: "Bad", text: "Convolution: missing.wav"))
        XCTAssertEqual(unit.preset?.name, "Good")
        let response = try unit.responseDB(frequencies: [20, 1_000, 20_000])
        XCTAssertEqual(response[0], -6, accuracy: 0.1)
        XCTAssertEqual(response[1], 0, accuracy: 0.1)
        XCTAssertEqual(response[2], -6, accuracy: 0.1)
    }

    func testNativeUserPresetIsPortableAcrossInstancesAndDocuments() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = NativeUserPresetStore(effect: "Equalizer", root: root)
        let writer = try EqualizerAudioUnit(componentDescription: Self.component, userPresetStore: library)
        try writer.applyPreset(name: "Desk", text: "Preamp: -6 dB", remember: true)
        try writer.applyPreset(name: "Desk", text: "Preamp: -12 dB", remember: true)

        let reader = try EqualizerAudioUnit(componentDescription: Self.component, userPresetStore: library)
        let saved = try XCTUnwrap(reader.userPresets.first { $0.name == "Desk" })
        XCTAssertEqual(reader.userPresets.count, 2)
        reader.shouldBypassEffect = true
        reader.currentPreset = saved
        XCTAssertEqual(reader.currentPreset?.number, saved.number)
        XCTAssertEqual(reader.preset?.preampDB, -6)
        let document = try roundtrip(XCTUnwrap(reader.fullStateForDocument))

        try reader.deleteUserPreset(saved)
        XCTAssertFalse(writer.userPresets.contains { $0.name == "Desk" })
        let restored = try EqualizerAudioUnit(componentDescription: Self.component, userPresetStore: library)
        restored.fullStateForDocument = document
        XCTAssertEqual(restored.preset?.preampDB, -6)
        XCTAssertTrue(restored.shouldBypassEffect)
    }

    private func roundtrip(_ state: [String: Any]) throws -> [String: Any] {
        let bytes = try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
    }
}
