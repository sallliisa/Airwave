import Foundation
import XCTest

final class EqualizerAPOParserTests: XCTestCase {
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

    func testMalformedFiltersReportTheirSourceLines() {
        let source = """
        # Invalid preset
        Preamp: NaN dB
        GraphicEQ: 20 0; 2e1 -3
        Filter 1: ON PK Fc 0 Hz Gain 1 dB Q 1
        Filter 2: ON PK Fc 440 Hz Gain inf dB Q 1
        Filter 3: ON PK Fc 440 Hz Gain 1 dB Q -1
        """
        XCTAssertThrowsError(try EqualizerAPOParser.parse(data: Data(source.utf8), filename: "bad.txt")) { error in
            XCTAssertEqual((error as? EqualizerParseError)?.issues.map(\.lineNumber), [2, 3, 4, 5, 6])
        }
    }
}
