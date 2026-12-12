import XCTest
@testable import Airwave

@MainActor
final class DeviceProfileManagementTests: XCTestCase {
    private let dac = profileDevice(id: 1, uid: "dac", name: "Interface", channels: 4)
    private let speakers = profileDevice(id: 2, uid: "speakers", name: "Speakers")

    func testDraftSurvivesDismissalAndSavesOnlyToOriginalOutput() throws {
        let profiles = DeviceProfileManager(defaults: try profileDefaults())
        profiles.updateAvailableOutputs([dac, speakers])
        profiles.observeCurrentOutput(dac)
        let popover = ConfigureOutputPopoverCoordinator(profiles: profiles)
        popover.present(deviceUID: dac.uid, deviceName: dac.name)
        let editor = try XCTUnwrap(popover.presentedEditor)
        editor.selectLeftChannel(4)
        editor.selectRightChannel(4)
        XCTAssertFalse(editor.canSave)
        editor.selectRightChannel(2)
        popover.dismissTransiently()

        profiles.observeCurrentOutput(speakers)
        popover.present(deviceUID: speakers.uid, deviceName: speakers.name)
        popover.cancelPresentedDraft(for: speakers.uid)
        XCTAssertTrue(profiles.profiles.isEmpty)
        popover.present(deviceUID: dac.uid, deviceName: dac.name)
        XCTAssertTrue(popover.savePresentedDraft(for: dac.uid))
        XCTAssertEqual(profiles.profile(for: dac.uid)?.outputChannels, .init(left: 4, right: 2))
        XCTAssertNil(profiles.currentProfile)
    }

    func testChannelShrinkPreservesSavedPairForRepair() throws {
        let profiles = DeviceProfileManager(defaults: try profileDefaults())
        profiles.updateAvailableOutputs([dac])
        let saved = StereoOutputChannels(left: 3, right: 4)
        XCTAssertTrue(profiles.setOutputChannels(saved, for: dac.uid))
        profiles.updateAvailableOutputs([profileDevice(id: 3, uid: dac.uid, name: dac.name)])
        let editor = ConfigureOutputCoordinator(deviceUID: dac.uid, deviceName: dac.name, profiles: profiles)
        XCTAssertFalse(editor.canSave)
        XCTAssertEqual(editor.leftChannel, 3)
        XCTAssertEqual(editor.rightChannel, 4)
        XCTAssertEqual(profiles.profile(for: dac.uid)?.outputChannels, saved)

        editor.selectLeftChannel(1)
        editor.selectRightChannel(2)
        XCTAssertTrue(editor.save())
        XCTAssertEqual(profiles.profile(for: dac.uid)?.outputChannels, .init(left: 1, right: 2))
    }
}
