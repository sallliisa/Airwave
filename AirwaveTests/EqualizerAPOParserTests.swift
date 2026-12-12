import Foundation
import XCTest
@testable import Airwave

enum TestResources {
    static func file(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: EqualizerAPOParserTests.self).url(forResource: name, withExtension: nil))
    }

    static func hrir(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "assets/hrtf"))
    }
}

@MainActor
final class EqualizerAPOParserTests: XCTestCase {
    func testTenFilterPresetMatchesItsReferenceFrequencyResponse() throws {
        let url = try TestResources.file("CCA CRA ParametricEq.txt")
        let definition = try EqualizerAPOParser.parse(data: Data(contentsOf: url), filename: url.lastPathComponent)
        let state = try ParametricEqualizerProcessor.prepare(definition: definition, sampleRate: 48_000)
        func energy(_ samples: [Float]) -> Double {
            samples.suffix(24_000).reduce(0) { $0 + Double($1 * $1) }
        }
        for (frequency, expectedDB) in [(20.0, -5.338), (1_000, -0.969), (10_000, -4.265)] {
            state.reset()
            let input = (0..<48_000).map { Float(sin(2 * .pi * frequency * Double($0) / 48_000)) }
            let output = withStereoInputs(input, input) { channels, left, right in
                state.process(inputLeft: channels[0]!, inputRight: channels[1], leftOutput: left,
                              rightOutput: right, frameCount: input.count)
            }
            for ear in [output.left, output.right] {
                XCTAssertEqual(10 * log10(energy(ear) / energy(input)), expectedDB, accuracy: 0.03)
            }
        }
    }

    func testRejectsMalformedGraphicEQWithSourceLine() throws {
        for argument in ["", "20", "20 0 30", "20 0;; 30 -3", "-20 0", "20 inf", "20 0; 2e1 -3"] {
            let error = try parseError("# comment\r\n\r\nGraphicEQ: \(argument)")

            XCTAssertEqual(error.issues.count, 1, argument)
            XCTAssertEqual(error.issues.first?.lineNumber, 3, argument)
        }
    }

    func testRejectsGraphicEQDeclarationsAndPointCountsAboveLimits() throws {
        let curves = Array(repeating: "GraphicEQ: 20 1", count: EqualizerAPOParser.maximumGraphicCurveCount + 1)
        let curveError = try parseError(curves.joined(separator: "\n"))
        XCTAssertEqual(curveError.issues.map(\.lineNumber), [curves.count])

        let points = (1...EqualizerAPOParser.maximumGraphicPointCount + 1).map { "\($0) 1" }
        let pointError = try parseError("GraphicEQ: " + points.joined(separator: "; "))
        XCTAssertEqual(pointError.issues.map(\.lineNumber), [1])
    }

    func testAcceptsRoomEQWizardAliasesAndDisabledSlotsInAnActivePreset() throws {
        let source = """
        Preamp: -1,5 dB
        Filter 1: ON Modal Fc 100 Hz Gain 3 dB Q 5.41 T60 target 100 ms
        Filter 2: OFF None
        Filter 3: OFF IIR Order 1 Coefficients 1 0 1 0
        """
        let definition = try EqualizerAPOParser.parse(data: Data(source.utf8), filename: "room.txt")
        XCTAssertEqual(definition.preampDB, -1.5)
        XCTAssertEqual(definition.filters.map(\.type), [.peaking])
        XCTAssertEqual(definition.filters.first?.shape, .q(5.41))
    }

    func testRejectsNonFiniteNonPositiveAndTooManyFilters() throws {
        let invalidNumbers = """
        Preamp: NaN dB
        Filter 1: ON PK Fc 0 Hz Gain 1 dB Q 1
        Filter 2: ON PK Fc 440 Hz Gain inf dB Q 1
        Filter 3: ON PK Fc 440 Hz Gain 1 dB Q -1
        Filter 4: ON BP Fc 440 Hz BW Oct 0
        Filter 5: ON AP Fc 440 Hz
        """
        let numberError = try parseError(invalidNumbers)
        XCTAssertEqual(numberError.issues.map(\.lineNumber), [1, 2, 3, 4, 5, 6])

        let filters = (1...65).map { "Filter \($0): ON PK Fc \($0) Hz Gain 1 dB Q 1" }.joined(separator: "\n")
        let limitError = try parseError(filters)
        XCTAssertTrue(limitError.issues.contains { $0.reason.contains("64") })
    }

    func testRejectsOversizedData() throws {
        let data = Data(repeating: 0x20, count: EqualizerAPOParser.maximumDataSize + 1)
        let error = try parseError(data: data, filename: "large.txt")
        XCTAssertEqual(error.filename, "large.txt")
        XCTAssertTrue(error.issues.contains { $0.reason.contains("1 MiB") })
    }

    private func parseError(_ source: String, filename: String = "test.txt") throws -> EqualizerParseError {
        try parseError(data: Data(source.utf8), filename: filename)
    }

    private func parseError(data: Data, filename: String) throws -> EqualizerParseError {
        do {
            _ = try EqualizerAPOParser.parse(data: data, filename: filename)
            XCTFail("Expected parser error")
            throw TestError.unexpectedSuccess
        } catch let error as EqualizerParseError { return error }
    }
}

private enum TestError: Error { case unexpectedSuccess }
