import Foundation
import XCTest
@testable import Airwave

@MainActor
final class DeviceProfileManagerTests: XCTestCase {
    func testV1ProfilesSurviveReconnectionAndRouteChanges() throws {
        let defaults = try profileDefaults()
        let spatial = UUID(), eq = UUID()
        let legacy: [String: Any] = [
            "deviceUID": "dac", "deviceName": "Legacy", "transport": "USB", "lastSeenAt": 123,
            "hrirPresetID": spatial.uuidString, "equalizerPresetID": eq.uuidString
        ]
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "profiles": [legacy]])
        defaults.set(data, forKey: DeviceProfileManager.storageKey)
        let profiles = DeviceProfileManager(defaults: defaults)
        profiles.observeCurrentOutput(profileDevice(id: 1, uid: "dac", name: "Headphones"))
        XCTAssertNil(profiles.currentProfile?.outputChannels)
        XCTAssertTrue(profiles.setOutputChannels(.init(left: 2, right: 1), for: "dac"))

        let restored = DeviceProfileManager(defaults: defaults)
        restored.observeCurrentOutput(profileDevice(id: 7, uid: "dac", name: "Reconnected"))
        let profile = try XCTUnwrap(restored.currentProfile)
        XCTAssertEqual(restored.profiles.count, 1)
        XCTAssertEqual(profile.deviceName, "Reconnected")
        XCTAssertEqual(profile.hrirPresetID, spatial)
        XCTAssertEqual(profile.equalizerPresetID, eq)
        XCTAssertEqual(profile.outputChannels, .init(left: 2, right: 1))
        XCTAssertFalse(restored.forgetProfile(deviceUID: "dac"))
        restored.observeCurrentOutput(nil)
        XCTAssertTrue(restored.forgetProfile(deviceUID: "dac"))
        XCTAssertTrue(DeviceProfileManager(defaults: defaults).profiles.isEmpty)
    }

    func testInvalidStoreSurvivesDiscoveryUntilFirstEdit() throws {
        let defaults = try profileDefaults()
        let badData = Data("not-json".utf8)
        defaults.set(badData, forKey: DeviceProfileManager.storageKey)
        let profiles = DeviceProfileManager(defaults: defaults)
        profiles.observeCurrentOutput(profileDevice(id: 1, uid: "dac", name: "Headphones"))
        XCTAssertEqual(defaults.data(forKey: DeviceProfileManager.storageKey), badData)
        let id = UUID()
        profiles.setEqualizerPresetID(id, for: "dac")
        XCTAssertEqual(DeviceProfileManager(defaults: defaults).profile(for: "dac")?.equalizerPresetID, id)
    }

    func testOnlyEligibleDevicesCanAcquireProfiles() throws {
        let profiles = DeviceProfileManager(defaults: try profileDefaults())
        let invalid = [
            profileDevice(id: 1, uid: "", name: "Unknown"),
            profileDevice(id: 2, uid: "mono", name: "Mono", channels: 1),
            profileDevice(id: 3, uid: "virtual", name: "Virtual", virtual: true)
        ]
        profiles.updateAvailableOutputs(invalid)
        for device in invalid {
            profiles.observeCurrentOutput(device)
            profiles.setEqualizerPresetID(UUID(), for: device.uid)
        }
        XCTAssertTrue(profiles.profiles.isEmpty)
        XCTAssertTrue(profiles.targets.isEmpty)
    }
}

extension XCTestCase {
    func profileDefaults() throws -> UserDefaults {
        let suite = "AirwaveTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func presetDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }
}

func profileDevice(
    id: UInt64, uid: String, name: String, transport: String = "built", virtual: Bool = false, aggregate: Bool = false,
    channels: Int = 2, streamCount: Int = 1, channelLabels: [UInt32]? = nil, rate: Double = 48_000,
    streams: [OutputStreamDescriptor]? = nil, preferredStereoChannels: StereoOutputChannels? = nil
) -> OutputDeviceDescriptor {
    OutputDeviceDescriptor(
        id: .init(id), uid: uid, name: name, transport: transport, channelLabels: channelLabels,
        outputChannelCount: channels, nominalSampleRate: rate, isVirtual: virtual, isAggregate: aggregate,
        outputStreamCount: streamCount, outputStreams: streams, preferredStereoChannels: preferredStereoChannels)
}
