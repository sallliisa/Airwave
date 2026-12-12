import Foundation
import XCTest
@testable import Airwave3

final class PresetMigrationStoreTests: XCTestCase {
    func testOneMalformedLibraryItemDoesNotHideTheRest() throws {
        let folder = try scratchDirectory()
        let url = folder.appending(path: "Presets.plist")
        let library = PresetMigrationStore(url: url)
        let state = try plist(["AirwaveSpatial.bundledPreset": "neutral"])
        let saved = PresetMigrationStore.Entry(id: UUID(), component: .airwaveSpatial, name: "Neutral", state: state)
        try library.mergeLegacy([saved])

        var onDisk = try readPlist(Data(contentsOf: url))
        var entries = try XCTUnwrap(onDisk["entries"] as? [[String: Any]])
        entries.insert(["name": "Broken"], at: 0)
        onDisk["entries"] = entries
        try plist(onDisk).write(to: url)

        XCTAssertEqual(try library.load(for: .airwaveSpatial), [saved])
        let added = PresetMigrationStore.Entry(id: UUID(), component: .airwaveSpatial, name: "Another", state: state)
        try library.mergeLegacy([added])
        XCTAssertEqual(try library.load(for: .airwaveSpatial), [added, saved])
    }
}
