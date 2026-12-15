import AVFoundation
import XCTest

final class EqualizerAudioUnitTests: AudioUnitTestCase {
    private func makeUnit() throws -> EqualizerAudioUnit {
        let component = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0x45714150,
            componentManufacturer: 0x536e6866, componentFlags: 0, componentFlagsMask: 0)
        return try EqualizerAudioUnit(componentDescription: component, userPresetStore: .init(effect: "Equalizer", root: root))
    }

    func testSavedRoomCorrectionSurvivesDeletingSourceAndPreset() throws {
        let source = root.appending(path: "Studio")
        let filters = source.appendingPathComponent("filters")
        try FileManager.default.createDirectory(at: filters, withIntermediateDirectories: true)
        let config = "Device: Studio\nIf: inputChannelCount == 6\nInclude: filters/Room.txt\nEndIf:"
        try Data(config.utf8).write(to: source.appending(path: "config.txt"))
        let room = "Channel: L\nPreamp: -6.020599913 dB\nChannel: all\nCopy: L=R R=L\nDelay: 1 samples\nConvolution: Room.wav"
        try Data(room.utf8).write(to: filters.appending(path: "Room.txt"))
        try wave([[0, 0.5, 0, 0], [0.25, 0, 0, 0]]).write(to: filters.appending(path: "Room.wav"))
        try makeUnit().importPreset(from: source, remember: true)
        let reader = try makeUnit()
        let imported = try XCTUnwrap(reader.userPresets.first)
        reader.currentPreset = imported
        let saved = try XCTUnwrap(reader.fullStateForDocument)
        try reader.deleteUserPreset(imported)
        try FileManager.default.removeItem(at: source)
        let input: [[Float]] = [[0.75, 0, 0, 0], [0.25, 0, 0, 0]]
        func restoredAudio(on name: String) throws -> [[Float]] {
            let unit = try makeUnit()
            let context = EqualizerAUState.OutputContext(deviceName: name, deviceUID: "interface", inputChannelCount: 6)
            unit.fullStateForDocument = EqualizerAUState.settingOutputContext(context, in: saved)
            try configure(unit)
            let audio = try render(unit, channels: input)
            return [audio.left, audio.right]
        }
        XCTAssertEqual(try restoredAudio(on: "Studio"), [[0, 0, 0.125, 0], [0, 0.09375, 0, 0]])
        XCTAssertEqual(try restoredAudio(on: "Speakers"), input)
    }

    func testCustomIIRAndTimedChannelDelayFollowTheHostRate() throws {
        let config = "Channel: L\nFilter: ON IIR Order 1 Coefficients 0.25 0 0.5 -0.25\nDelay: 0.03125 ms"
        for (rate, delay) in [(48_000.0, 2), (96_000.0, 3)] {
            let samples = try impulse(config, rate: rate, blocks: [2, delay + 2])
            XCTAssertEqual(samples, Array(repeating: 0, count: delay) + [0.5, 0.25, 0.125, 0.0625])
        }
    }

    func testBadImportLeavesRoomEQWizardResponseIntact() throws {
        let unit = try makeUnit()
        try unit.applyPreset(name: "Room", text: """
        Preamp: -6,0 dB
        Filter 1: ON Modal Fc 1000 Hz Gain 6 dB Q 1 T60 target 100 ms
        Filter 2: OFF None
        """)
        try configure(unit)
        XCTAssertThrowsError(try unit.applyPreset(name: "Bad", text: "Preamp: NaN dB\nGraphicEQ: 20 0; 2e1 -3")) { error in
            XCTAssertEqual((error as? EqualizerParseError)?.issues.map(\.lineNumber), [1, 2])
        }
        XCTAssertThrowsError(try unit.applyPreset(name: "Missing IR", text: "Convolution: missing.wav"))
        let response = try unit.responseDB(frequencies: [20, 1_000, 20_000])
        XCTAssertEqual(response[0], -6, accuracy: 0.1)
        XCTAssertEqual(response[1], 0, accuracy: 0.1)
        XCTAssertEqual(response[2], -6, accuracy: 0.1)
    }

    private func impulse(_ source: String, rate: Double, blocks: [Int]) throws -> [Float] {
        let unit = try makeUnit()
        try unit.applyPreset(name: "Reference", text: source)
        try configure(unit, sampleRate: rate)
        var result: [Float] = []
        for size in blocks {
            let silence = [Float](repeating: 0, count: size)
            var input = silence
            if result.isEmpty { input[0] = 1 }
            let output = try render(unit, channels: [input, silence], timestamp: Double(result.count))
            XCTAssertEqual(output.right, silence)
            result += output.left
        }
        return result
    }

    func testGraphicEQAcrossCallbackBoundaries() throws {
        let curve = "GraphicEQ: 20 0; 45 0; 50 -12; 55 0; 100 0; 400 -6; 1600 -3; 6400 2; 12000 -8"
        // Independent reference from Equalizer APO's 16384-tap design,
        // including its half-bin mirror and cosine window.
        let indices = [0, 1, 17, 255, 256, 257, 4999]
        let references: [(rate: Double, taps: [Float])] = [
            (44_100, [0.57501936, 0.28595823, 0.000403064, -0.000187667, -0.000176473, -0.000194593, 0.000001129]),
            (48_000, [0.55809546, 0.27237153, 0.008659942, -0.000332404, -0.000331685, -0.000344128, 0.000001433]),
            (96_000, [0.47136545, 0.14744756, 0.014841376, 0.000128640, 0.000127670, 0.000118924, 0.000058199])]
        for (rate, taps) in references {
            let samples = try impulse(curve, rate: rate, blocks: [1, 27, 228, 513, 4096, 435])
            for (index, expected) in zip(indices, taps) {
                XCTAssertEqual(samples[index], expected, accuracy: 5e-7, "\(rate) Hz, tap \(index)")
            }
        }
    }

    func testImportedParametricFiltersMatchEqualizerAPOImpulseResponses() throws {
        // Reference samples from Equalizer APO's BiQuad and BiQuadFilter equations.
        let cases: [(Double, String, [Float])] = [
            (48_000, "LP Fc 2000 Hz", [0.0144014403, 0.0523203343, 0.0898945693, 0.1106648504]),
            (48_000, "HPQ Fc 2000 Hz Q 0.5", [0.7808611706, -0.3633706411, -0.2365508288, -0.1490744134]),
            (48_000, "BP Fc 2500 Hz", [0.1851979976, 0.2857829436, 0.1391983006, 0.0348697533]),
            (48_000, "NO Fc 2500 Hz", [0.9946712236, -0.0100381801, -0.0083088444, -0.0057207400]),
            (48_000, "AP Fc 2500 Hz Q 0.8", [0.6654180669, -0.5276472669, -0.2748991716, -0.0824194659]),
            (48_000, "PEQ Fc 9000 Hz Gain -5 dB BW Oct 1.2", [0.8221676675, -0.0808030994, 0.1744335237, 0.0943969682]),
            (96_000, "PEQ Fc 9000 Hz Gain -5 dB BW Oct 1.2", [0.8895936079, -0.1372833091, -0.0055938098, 0.0610639478]),
            (48_000, "LS 6dB Fc 300 Hz Gain 7.2 dB", [1.0248652204, 0.0487725127, 0.0468935606, 0.0450869947]),
            (48_000, "HS Fc 5000 Hz Gain -6 dB Q 0.8", [0.5699561039, 0.1386934700, 0.1280423321, 0.0994074491]),
            (48_000, "LS Fc 400 Hz Gain 9 dB", [1.0206968966, 0.0415839443, 0.0419199474, 0.0421697286]),
            (48_000, "HSC 10.8 dB Fc 6000 Hz Gain 5 dB", [1.5231186084, -0.3857796827, -0.1667669698, -0.0302728733])]
        for (rate, filter, expected) in cases {
            let samples = try impulse("Filter 1: ON \(filter)", rate: rate, blocks: [expected.count])
            for (actual, value) in zip(samples, expected) { XCTAssertEqual(actual, value, accuracy: 2e-6, filter) }
        }
    }

    func testExpressionEvaluationAndInlineExpansion() throws {
        var expr = EqualizerConfigExpression(.init(sampleRate: 48_000, inputChannelCount: 6, deviceName: "Studio", deviceUID: "uid-1"))
        XCTAssertEqual(try expr.evaluate("x = 2 + 3 * 4 ^ 2; x += 1; (int)(x / 2)"), .number(25))
        XCTAssertEqual(try expr.evaluate("false and missingVar"), .bool(false))
        XCTAssertEqual(try expr.evaluate("true or missingVar"), .bool(true))
        XCTAssertEqual(try expr.evaluate("inputChannelCount == 6 ? sum({1, 2, 3}) : missingVar"), .number(6))
        XCTAssertEqual(try expr.evaluate("a = {10, 20, 30}; sizeof(a) + a[1]"), .number(23))
        XCTAssertEqual(try expr.evaluate("regexReplace(\"o+\", tolower(deviceName), \"0\")"), .string("studi0"))
        XCTAssertEqual(try expr.evaluate("regexSearch(\"([a-z]+)-([0-9]+)\", deviceUID)[2]"), .string("1"))
        XCTAssertEqual(try expr.evaluate("str2dbl(\" 3.5 \") + strlen(\"ab\") + (1 << 3)"), .number(13.5))
        XCTAssertEqual(try expr.expandInline("Preamp: `x == 51 ? -6 : 0` dB"), "Preamp: -6 dB")
        XCTAssertNoThrow(try EqualizerConfigExpression.validateSyntax("a = 1; false and unknownVar ? readRegString(\"k\") : {1, 2}[0]"))
        XCTAssertThrowsError(try EqualizerConfigExpression.validateSyntax("1 = 2"))
        XCTAssertThrowsError(try expr.evaluate("readRegString(\"k\")"))
    }
}
