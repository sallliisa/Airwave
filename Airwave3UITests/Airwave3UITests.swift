import XCTest

@MainActor
final class Airwave3UITests: XCTestCase {
    func testOnboardingResumesAndAddsMultipleEffects() throws {
        try withApp(setupPending: true) { app, _ in
            let next = app.buttons["setup-next"]
            XCTAssertTrue(next.waitForExistence(timeout: 8))
            next.click()
            let capture = app.buttons["test-capture"]
            XCTAssertTrue(capture.waitForExistence(timeout: 4))
            app.terminate()
            app.launch()
            XCTAssertTrue(capture.waitForExistence(timeout: 8))
            XCTAssertFalse(app.buttons["global-bypass"].exists)
            next.click()
            let addEffects = app.buttons["setup-add-effect"]
            XCTAssertTrue(addEffects.waitForExistence(timeout: 4))
            addEffects.click()

            let search = app.textFields["effect-search"]
            XCTAssertTrue(search.waitForExistence(timeout: 4))
            search.typeText("AULowpass")
            app.buttons["Add AULowpass"].click()
            XCTAssertTrue(app.staticTexts["1 added"].exists)

            search.click()
            app.typeKey("a", modifierFlags: .command)
            search.typeText("AUDelay")
            app.buttons["Add AUDelay"].click()
            XCTAssertTrue(app.staticTexts["2 added"].exists)
            app.buttons["Done"].click()

            let cards = app.buttons.matching(identifier: "open-editor")
            XCTAssertTrue(cards.element(boundBy: 1).waitForExistence(timeout: 4))
            XCTAssertEqual(cards.element(boundBy: 0).label, "Open AULowpass controls")
            XCTAssertEqual(cards.element(boundBy: 1).label, "Open AUDelay controls")
        }
    }

    func testDeviceActionsResetConnectedEffectsAndRemoveOfflineProfiles() throws {
        let profiles = try plist([offlineDeviceID: [
            "name": "Test Headphones", "slots": [] as [String], "outputChannels": ["left": 1, "right": 2],
        ]])
        try withApp(profiles: profiles) { app, profile in
            let picker = app.descendants(matching: .any).matching(identifier: "current-output").firstMatch
            let actions = app.buttons["device-actions"]
            let configure = app.menuItems["Configure Output…"]
            let reset = app.menuItems["Reset Effects…"]
            let remove = app.menuItems["Remove Saved Profile…"]
            XCTAssertTrue(actions.waitForExistence(timeout: 8))

            if (picker.value as? String)?.hasSuffix(", live output") == true {
                addLowpass(to: app)
                XCTAssertTrue(app.buttons["open-editor"].waitForExistence(timeout: 4))
                actions.click()
                XCTAssertTrue(reset.waitForExistence(timeout: 4))
                XCTAssertFalse(remove.exists)
                reset.click()
                app.windows["Airwave"].sheets.buttons["Reset Effects"].click()
                XCTAssertTrue(app.staticTexts["No effects yet"].waitForExistence(timeout: 4))
            }

            selectOfflineDevice(in: app)
            actions.click()
            XCTAssertTrue(configure.waitForExistence(timeout: 4))
            XCTAssertFalse(reset.exists)
            configure.click()
            XCTAssertTrue(app.staticTexts["Configure Output"].waitForExistence(timeout: 4))
            XCTAssertTrue(app.buttons["Use macOS Default"].isEnabled)
            app.buttons["Cancel"].click()

            actions.click()
            XCTAssertTrue(remove.waitForExistence(timeout: 4))
            remove.click()
            app.windows["Airwave"].sheets.buttons["Remove Saved Profile"].click()
            XCTAssertNotEqual(picker.value as? String, "Test Headphones")
            let data = try Data(contentsOf: profile)
            let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertNil(saved[offlineDeviceID])
        }
    }

    func testMixerEditsAndClearsSavedAdjustmentsWithMenuBarHidden() throws {
        let id = "test.mixer.browser"
        let adjustments = try plist([id: [
            "name": "Test Browser", "volume": 25.0, "isMuted": true, "bundleID": id,
        ]])
        try withApp(preferences: ["Host.AppMixer.Adjustments": adjustments]) { app, _ in
            let nav = app.buttons["app-mixer"]
            XCTAssertTrue(nav.waitForExistence(timeout: 8))
            nav.click()

            let mute = app.buttons["app-mixer-mute.\(id)"]
            let slider = app.sliders["app-mixer-volume.\(id)"]
            XCTAssertFalse(slider.exists)
            try openSavedAdjustments(in: app)
            XCTAssertTrue(mute.waitForExistence(timeout: 5))
            XCTAssertEqual(mute.label, "Unmute Test Browser")
            XCTAssertEqual(app.buttons["global-bypass"].value as? String, "Off")
            let originalValue = try XCTUnwrap(slider.value as? NSNumber)
            slider.adjust(toNormalizedSliderPosition: 0.4)
            XCTAssertNotEqual(slider.value as? NSNumber, originalValue)
            mute.click()
            XCTAssertEqual(mute.label, "Mute Test Browser")
            let savedValue = try XCTUnwrap(slider.value as? NSNumber)

            app.terminate()
            app.launch()
            XCTAssertTrue(nav.waitForExistence(timeout: 8))
            nav.click()
            try openSavedAdjustments(in: app)
            XCTAssertTrue(mute.waitForExistence(timeout: 5))
            XCTAssertEqual(mute.label, "Mute Test Browser")
            XCTAssertEqual(slider.value as? NSNumber, savedValue)
            app.staticTexts["app-mixer-name.\(id)"].rightClick()
            app.menuItems["Clear Saved Adjustment"].click()
            XCTAssertTrue(slider.waitForNonExistence(timeout: 4))
        }
    }

    func testOutputMenusAndVolumeListUpdateWhenADeviceConnects() throws {
        let id = "test.mixer.hotplug"
        let name = "Fixture USB Headphones"
        let adjustments = try plist([id: ["name": "Test Browser", "volume": 25.0, "isMuted": false]])

        try withApp(preferences: ["Host.AppMixer.Adjustments": adjustments]) { app, profile in
            let mixer = app.buttons["app-mixer"]
            XCTAssertTrue(mixer.waitForExistence(timeout: 8))
            mixer.click()
            try openSavedAdjustments(in: app)

            let mixerPicker = app.descendants(matching: .any).matching(identifier: "app-mixer-output.\(id)").firstMatch
            XCTAssertTrue(mixerPicker.waitForExistence(timeout: 4))
            let newOutput = app.menuItems[name]
            let volumeRow = app.staticTexts[name]
            XCTAssertFalse(volumeRow.exists)
            mixerPicker.click()
            XCTAssertTrue(app.menuItems["Follow System Output"].waitForExistence(timeout: 4))
            XCTAssertFalse(newOutput.exists)
            app.typeKey(.escape, modifierFlags: [])

            try plist(["fixture-output.hotplug": name]).write(to: profile.appendingPathExtension("outputs"), options: .atomic)

            XCTAssertTrue(volumeRow.waitForExistence(timeout: 6))
            mixerPicker.click()
            XCTAssertTrue(newOutput.waitForExistence(timeout: 4))
            newOutput.click()
            XCTAssertEqual(mixerPicker.value as? String, name)
            mixerPicker.click()
            app.menuItems["Follow System Output"].click()
            XCTAssertEqual(mixerPicker.value as? String, "Follow System Output")

            app.buttons["effects"].click()
            let effectsPicker = app.descendants(matching: .any).matching(identifier: "current-output").firstMatch
            XCTAssertTrue(effectsPicker.waitForExistence(timeout: 4))
            effectsPicker.click()
            XCTAssertTrue(newOutput.waitForExistence(timeout: 4), "\(name) should appear in Effects after connecting")
            app.typeKey(.escape, modifierFlags: [])
            mixer.click()
            XCTAssertTrue(volumeRow.waitForExistence(timeout: 4))
            try plist([:]).write(to: profile.appendingPathExtension("outputs"), options: .atomic)
            XCTAssertTrue(volumeRow.waitForNonExistence(timeout: 5))
        }
    }

    func testMenuBarReopensTheMainWindowOnItsLastTab() throws {
        try withApp(preferences: ["Host.Application.ShowInMenuBar": true]) { app, profile in
            let outputID = "fixture-output.menu"
            let outputName = "Fixture Menu Headphones"
            try plist([outputID: outputName]).write(to: profile.appendingPathExtension("outputs"), options: .atomic)
            let effectsHeading = app.staticTexts["Effects"]
            XCTAssertTrue(effectsHeading.waitForExistence(timeout: 8))
            app.buttons["app-mixer"].click()
            let mixerHeading = app.staticTexts["Mixer"]
            XCTAssertTrue(mixerHeading.waitForExistence(timeout: 4))
            let close = app.windows.firstMatch.buttons[XCUIIdentifierCloseWindow]
            XCTAssertTrue(close.exists)
            close.click()
            XCTAssertTrue(mixerHeading.waitForNonExistence(timeout: 4))
            XCTAssertNotEqual(app.state, .notRunning)

            let menu = app.statusItems.matching(NSPredicate(
                format: "identifier == %@ OR label == %@", "hostMenu", "Airwave"
            )).firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 5))
            menu.click()
            let open = app.buttons["Settings…"]
            XCTAssertTrue(open.waitForExistence(timeout: 4))
            let outputVolume = app.buttons["menu-output-volume"]
            let output = app.staticTexts[outputName]
            XCTAssertTrue(outputVolume.exists)
            XCTAssertEqual(outputVolume.label, "Output Devices")
            XCTAssertFalse(output.exists)
            outputVolume.click()
            XCTAssertTrue(output.waitForExistence(timeout: 5))
            outputVolume.click()
            XCTAssertTrue(output.waitForNonExistence(timeout: 5))

            open.click()
            XCTAssertTrue(mixerHeading.waitForExistence(timeout: 4))
        }
    }

    func testDuplicateAudioUnitsCanBeDraggedByTheCardAndRestored() throws {
        try withApp(profiles: offlineProfile) { app, _ in
            selectOfflineDevice(in: app)
            addLowpass(to: app)
            addLowpass(to: app)
            let cards = app.buttons.matching(identifier: "open-editor")
            XCTAssertTrue(cards.element(boundBy: 1).waitForExistence(timeout: 5))
            XCTAssertEqual(cards.count, 2)
            XCTAssertEqual(cards.element(boundBy: 0).label, cards.element(boundBy: 1).label)

            let bypasses = app.buttons.matching(identifier: "bypass-effect")
            bypasses.element(boundBy: 0).click()
            XCTAssertTrue(bypasses.element(boundBy: 0).label.hasPrefix("Enable "))
            XCTAssertTrue(bypasses.element(boundBy: 1).label.hasPrefix("Bypass "))
            XCTAssertFalse(app.windows["AULowpass"].exists)

            let rightEdge = cards.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
            for offset in [CGVector(dx: -36, dy: -11), CGVector(dx: -12, dy: 11)] {
                rightEdge.withOffset(offset).click()
                XCTAssertTrue(app.menuItems["Move Down"].waitForExistence(timeout: 4))
                app.typeKey(.escape, modifierFlags: [])
                XCTAssertFalse(app.windows["AULowpass"].exists)
            }

            let source = cards.element(boundBy: 0)
                .coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.4))
            let target = cards.element(boundBy: 1)
                .coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.7))
            let outsideChain = app.buttons["effects"]
                .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            source.click(forDuration: 0.25, thenDragTo: outsideChain, withVelocity: .slow, thenHoldForDuration: 0.25)
            XCTAssertTrue(bypasses.element(boundBy: 0).label.hasPrefix("Enable "))
            XCTAssertFalse(app.windows["AULowpass"].exists)

            source.click(forDuration: 0.25, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.4)
            let moved = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label BEGINSWITH %@", "Enable "),
                object: bypasses.element(boundBy: 1)
            )
            XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 4), .completed)
            XCTAssertTrue(bypasses.element(boundBy: 0).label.hasPrefix("Bypass "))
            XCTAssertFalse(app.windows["AULowpass"].exists)

            cards.element(boundBy: 1).click()
            let editor = app.windows["AULowpass"]
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
            XCTAssertEqual(editor.buttons["editor-bypass-effect"].value as? String, "Off")

            app.terminate()
            app.launch()
            selectOfflineDevice(in: app)
            XCTAssertTrue(bypasses.element(boundBy: 1).waitForExistence(timeout: 4))
            XCTAssertTrue(bypasses.element(boundBy: 1).label.hasPrefix("Enable "))
            XCTAssertTrue(bypasses.element(boundBy: 0).label.hasPrefix("Bypass "))
        }
    }

    func testEffectCardAndControlsShareTheSamePowerState() throws {
        try withApp(profiles: offlineProfile) { app, _ in
            selectOfflineDevice(in: app)
            addLowpass(to: app)
            let mainWindow = app.windows["Airwave"]
            let cardPower = mainWindow.buttons["bypass-effect"]
            XCTAssertTrue(cardPower.waitForExistence(timeout: 5))
            mainWindow.buttons["open-editor"].click()

            let editor = app.windows["AULowpass"]
            let editorPower = editor.buttons["editor-bypass-effect"]
            XCTAssertTrue(editorPower.waitForExistence(timeout: 8))
            XCTAssertEqual(editorPower.value as? String, "On")
            editorPower.click()
            XCTAssertEqual(editorPower.value as? String, "Off")
            XCTAssertEqual(cardPower.value as? String, "Off")
            XCTAssertEqual(mainWindow.buttons["open-editor"].value as? String, "Bypassed")
            mainWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.03)).click()
            cardPower.click()
            XCTAssertEqual(cardPower.value as? String, "On")
            XCTAssertEqual(editorPower.value as? String, "On")
        }
    }

    func testMissingEqualizerPresetCanBeRestoredFromTheAudioUnitControls() throws {
        let component = ["type": 0x61756678, "subtype": 0x45714150, "manufacturer": 0x536E6866]
        let profiles = try plist([offlineDeviceID: ["name": "Test Headphones", "slots": [[
            "id": UUID().uuidString, "component": component, "name": "Equalizer", "manufacturer": "Airwave",
            "isBypassed": true, "migrationIssue": "The Airwave 2 preset is unavailable.",
        ]]]])
        try withApp(profiles: profiles) { app, profile in
            selectOfflineDevice(in: app)
            let issue = app.buttons["effect-issue"]
            let controls = app.buttons["open-editor"]
            XCTAssertTrue(issue.waitForExistence(timeout: 4))
            XCTAssertTrue(controls.exists)
            XCTAssertFalse(app.buttons["open-presets"].exists)

            controls.click()
            let editor = app.windows["Equalizer"]
            XCTAssertTrue(editor.waitForExistence(timeout: 8))
            let power = editor.buttons["editor-bypass-effect"]
            XCTAssertTrue(power.exists)
            XCTAssertFalse(power.isEnabled)
            let picker = editor.descendants(matching: .any).matching(identifier: "eq-presets").firstMatch
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            picker.click()
            let replacement = editor.descendants(matching: .any).matching(identifier: "Bass Booster").firstMatch
            XCTAssertTrue(replacement.waitForExistence(timeout: 4))
            replacement.click()
            XCTAssertTrue(issue.waitForNonExistence(timeout: 5))
            XCTAssertTrue(power.isEnabled)
            XCTAssertEqual(power.value as? String, "On")

            let bytes = try Data(contentsOf: profile)
            let saved = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
            let device = try XCTUnwrap(saved[offlineDeviceID] as? [String: Any])
            let slots = try XCTUnwrap(device["slots"] as? [[String: Any]])
            let state = try XCTUnwrap(slots.first?["state"] as? Data)
            let preset = try XCTUnwrap(PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any])
            XCTAssertEqual(preset["Equalizer.presetName"] as? String, "Bass Booster")
            XCTAssertEqual(slots.first?["isBypassed"] as? Bool, false)
            XCTAssertNil(slots.first?["migrationIssue"])
        }
    }

    private func openSavedAdjustments(in app: XCUIApplication) throws {
        let disclosure = app.buttons["saved-adjustments"]
        let state = try XCTUnwrap(disclosure.waitForExistence(timeout: 4) ? disclosure.value : nil)
        XCTAssertEqual(state as? String, "Collapsed")
        disclosure.click()
    }

    private let offlineDeviceID = "test.offline.headphones"

    private var offlineProfile: Data {
        get throws {
            try plist([offlineDeviceID: ["name": "Test Headphones", "slots": [] as [String]]])
        }
    }

    private func selectOfflineDevice(in app: XCUIApplication) {
        let picker = app.descendants(matching: .any).matching(identifier: "current-output").firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        if picker.value as? String != "Test Headphones" {
            picker.click()
            let offline = app.menuItems["Test Headphones"]
            XCTAssertTrue(offline.waitForExistence(timeout: 4))
            offline.click()
            XCTAssertTrue(picker.waitForExistence(timeout: 4))
        }
        XCTAssertEqual(picker.value as? String, "Test Headphones")
    }

    private func addLowpass(to app: XCUIApplication) {
        app.buttons["add-effect"].click()
        let search = app.textFields["effect-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("AULowpass")
        let component = app.buttons["Add AULowpass"]
        XCTAssertTrue(component.waitForExistence(timeout: 5), "The Apple AULowpass effect should be available.")
        component.click()
    }

    private func withApp(
        setupPending: Bool = false,
        preferences: [String: Any] = [:],
        profiles: Data? = nil,
        run: (XCUIApplication, URL) throws -> Void
    ) throws {
        continueAfterFailure = false
        let scratch = FileManager.default.temporaryDirectory.appending(path: "airwave-ui-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let profile = scratch.appending(path: "profiles.plist")
        try profiles?.write(to: profile)
        var values = preferences
        values["ProcessingEnabled"] = false
        try plist(values).write(to: profile.appendingPathExtension("preferences"))

        let app = XCUIApplication()
        app.launchEnvironment["SYSTEM_AUDIO_HOST_TEST_PROFILE"] = profile.path
        if setupPending {
            app.launchEnvironment["SYSTEM_AUDIO_HOST_TEST_SETUP"] = "pending"
        }
        app.launch()
        defer { app.terminate() }
        try run(app, profile)
    }

    private func plist(_ value: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
    }
}
