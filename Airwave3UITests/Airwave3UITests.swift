import XCTest

@MainActor final class Airwave3UITests: XCTestCase {
    func testReplacingAMissingPresetRestoresTheEffectAfterRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: folder)
        }
        let profile = folder.appending(path: "profiles.plist")
        let slot: [String: Any] = ["id": UUID().uuidString, "name": "Equalizer", "manufacturer": "Airwave",
            "component": ["type": 0x61756678, "subtype": 0x45714150, "manufacturer": 0x536E6866],
            "isBypassed": true, "migrationIssue": "Missing preset"]
        let device: [String: Any] = ["name": "Test Headphones", "slots": [slot]]
        try PropertyListSerialization.data(fromPropertyList: ["offline": device], format: .binary, options: 0).write(to: profile)
        app.launchEnvironment["SYSTEM_AUDIO_HOST_TEST_PROFILE"] = profile.path

        let editor = app.windows["Equalizer"]
        let power = editor.buttons["editor-bypass-effect"]
        let preset = editor.descendants(matching: .any)["eq-presets"]
        func openEditor() {
            app.launch()
            XCTAssertTrue(app.scrollViews["app-mixer-list"].waitForExistence(timeout: 8))
            app.buttons["effects"].click()
            let output = app.descendants(matching: .any)["current-output"]
            XCTAssertTrue(output.waitForExistence(timeout: 8))
            if output.value as? String != "Test Headphones" {
                output.click()
                app.menuItems["Test Headphones"].click()
            }
            app.buttons["open-editor"].click()
            XCTAssertTrue(power.waitForExistence(timeout: 8))
        }
        openEditor()
        XCTAssertFalse(power.isEnabled)
        XCTAssertTrue(preset.waitForExistence(timeout: 5))
        preset.click()
        let bassBooster = editor.menuItems["Bass Booster"].firstMatch
        XCTAssertTrue(bassBooster.waitForExistence(timeout: 5))
        bassBooster.click()
        XCTAssertTrue(app.buttons["effect-issue"].waitForNonExistence(timeout: 8))
        app.terminate()
        openEditor()
        XCTAssertEqual(power.value as? String, "On")
        XCTAssertEqual(preset.value as? String, "Bass Booster")
    }
}
