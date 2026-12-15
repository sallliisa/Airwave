import XCTest

@MainActor final class Airwave3UITests: XCTestCase {
    func testWorkspaceOpensOnMixerAndExitingSetupReturnsToSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        app.launchEnvironment["SYSTEM_AUDIO_HOST_TEST_PROFILE"] = folder.appending(path: "profiles.plist").path
        app.launch()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: folder)
        }

        let mixer = app.scrollViews["app-mixer-list"]
        XCTAssertTrue(mixer.waitForExistence(timeout: 8))
        app.buttons["application-settings"].click()
        app.buttons["setup-troubleshooting"].click()
        app.buttons["exit-setup"].click()
        XCTAssertTrue(app.buttons["setup-troubleshooting"].waitForExistence(timeout: 5))
    }

    func testOutputChannelsCanBeResetFromSettingsForADisconnectedOutput() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: folder)
        }
        let profile = folder.appending(path: "profiles.plist")
        let device: [String: Any] = ["name": "Test Interface", "slots": [], "outputChannels": ["left": 3, "right": 4]]
        try PropertyListSerialization.data(fromPropertyList: ["offline": device], format: .binary, options: 0).write(to: profile)
        app.launchEnvironment["SYSTEM_AUDIO_HOST_TEST_PROFILE"] = profile.path

        app.launch()
        app.buttons["application-settings"].click()
        let launchAtLogin = app.descendants(matching: .any)["launch-at-login"]
        let menuBar = app.descendants(matching: .any)["show-in-menu-bar"]
        let outputChannels = app.buttons["output-channels"]
        XCTAssertLessThan(launchAtLogin.frame.midY, menuBar.frame.midY)
        XCTAssertLessThan(menuBar.frame.midY, outputChannels.frame.midY)
        XCTAssertLessThan(outputChannels.frame.midY, app.buttons["setup-troubleshooting"].frame.midY)
        let settingsTitle = app.staticTexts["Settings"].frame
        outputChannels.click()
        let channelsTitle = app.staticTexts["Output Channels"]
        let back = app.buttons["Back to Settings"]
        XCTAssertTrue(channelsTitle.waitForExistence(timeout: 5))
        XCTAssertEqual(channelsTitle.frame.midY, settingsTitle.midY, accuracy: 1)
        XCTAssertEqual(channelsTitle.frame.height, settingsTitle.height, accuracy: 1)
        XCTAssertEqual(back.frame.midY, channelsTitle.frame.midY, accuracy: 1)
        XCTAssertLessThan(back.frame.maxX, channelsTitle.frame.minX)
        let configure = app.buttons["configure-output.offline"]
        configure.click()
        app.buttons["Use macOS Default"].click()
        XCTAssertTrue(app.buttons["Use macOS Default"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(configure.waitForNonExistence(timeout: 5))
        back.click()
        XCTAssertTrue(app.buttons["output-channels"].waitForExistence(timeout: 5))

        let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: profile), format: nil)
        let devices = try XCTUnwrap(saved as? [String: [String: Any]])
        let output = try XCTUnwrap(devices["offline"])
        XCTAssertEqual(output["name"] as? String, "Test Interface")
        XCTAssertNil(output["outputChannels"])
    }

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
        preset.click()
        editor.descendants(matching: .any)["Bass Booster"].click()
        XCTAssertTrue(app.buttons["effect-issue"].waitForNonExistence(timeout: 5))
        app.terminate()
        openEditor()
        XCTAssertEqual(power.value as? String, "On")
        XCTAssertEqual(preset.value as? String, "Bass Booster")
    }
}
