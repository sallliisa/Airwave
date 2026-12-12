import AudioToolbox
import AVFoundation
import CoreAudio
import Synchronization
@testable import Airwave3
import XCTest

extension XCTestCase {
    func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func scratchProfiles() throws -> ProfileStore {
        ProfileStore(url: try scratchDirectory().appending(path: "profiles.plist"))
    }

    func isolatedDefaults(processing: Bool? = nil) throws -> UserDefaults {
        let domain = "Airwave3Tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { defaults.removePersistentDomain(forName: domain) }
        if let processing { defaults.set(processing, forKey: "ProcessingEnabled") }
        return defaults
    }
}

final class SystemAudioHostTests: XCTestCase {
    private static let airwaveID = ComponentID(AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x41777370,
        componentManufacturer: 0x41777665,
        componentFlags: 0,
        componentFlagsMask: 0
    ))

    func testOnlyExplicitHardwareTestsCanCaptureSystemAudio() {
        XCTAssertTrue(AudioCapturePolicy.current.isTestHost)
        XCTAssertTrue(AudioCapturePolicy(environment: [:]).allowsProcessTaps)
        for key in ["XCTestConfigurationFilePath", "XCTestSessionIdentifier", "XCInjectBundleInto"] {
            var environment = [key: "runner"]
            XCTAssertFalse(AudioCapturePolicy(environment: environment).allowsProcessTaps)
            environment["SYSTEM_AUDIO_HOST_LIVE"] = "1"
            XCTAssertTrue(AudioCapturePolicy(environment: environment).allowsProcessTaps)
            environment["SYSTEM_AUDIO_HOST_TEST_PROFILE"] = "fixture"
            XCTAssertFalse(AudioCapturePolicy(environment: environment).allowsProcessTaps)
        }
    }

    func testProfilesKeepOrderedDuplicateInstancesAndSeparateDevices() throws {
        let store = try scratchProfiles()

        let airwave = EffectComponent(id: Self.airwaveID, name: "Spatial", manufacturer: "Airwave")
        var first = EffectSlot(airwave)
        first.state = Data([7, 12])
        var second = EffectSlot(airwave)
        second.isBypassed = true
        let speaker = EffectSlot(airwave)

        XCTAssertEqual(try store.load(), [:])
        try store.save([
            "Headphones": DeviceProfile(name: "Headphones", sampleRate: 44_100, slots: [second, first]),
            "Speakers": DeviceProfile(name: "Speakers", sampleRate: 48_000, slots: [speaker]),
        ])
        let restored = try store.load()
        XCTAssertEqual(restored["Headphones"]?.slots, [second, first])
        XCTAssertEqual(restored["Speakers"]?.slots, [speaker])
        XCTAssertNotEqual(restored["Headphones"]?.slots[0].id, restored["Headphones"]?.slots[1].id)
    }

    func testLegacyProfilesKeepTheirOrderAndPluginState() throws {
        let location = try scratchDirectory().appending(path: "legacy.plist")
        let airwave = EffectComponent(id: Self.airwaveID, name: "Spatial", manufacturer: "Airwave")
        var first = EffectSlot(airwave)
        first.state = Data([1, 3, 5])
        var second = EffectSlot(airwave)
        second.isBypassed = true
        try PropertyListEncoder().encode(["legacy": [second, first]]).write(to: location)
        let store = ProfileStore(url: location)
        let restored = try store.load()
        XCTAssertEqual(restored["legacy"]?.slots, [second, first])
        XCTAssertEqual(restored["legacy"]?.name, "legacy")
        XCTAssertNil(restored["legacy"]?.sampleRate)
        try store.save(restored)
        XCTAssertEqual(try store.load(), restored)
    }

    @MainActor
    func testSavedEqualizerGetsAirwaveAuthorAndKeepsItsPreset() throws {
        let store = try scratchProfiles()
        var slot = EffectSlot(EffectComponent(id: .airwaveEqualizer, name: "Equalizer", manufacturer: "South Neuhof"))
        slot.state = Data([7, 12])
        slot.isBypassed = true
        try store.save(["headphones": DeviceProfile(name: "Headphones", slots: [slot])])

        let host = HostController(store: store, defaults: try isolatedDefaults(), currentOutput: { throw CocoaError(.fileNoSuchFile) },
                                  availableOutputs: { [] })
        defer { host.shutdown() }

        XCTAssertEqual(host.effectSlot(slot.id, for: "headphones")?.manufacturer, "Airwave")
        let saved = try XCTUnwrap(store.load()["headphones"]?.slots.first)
        XCTAssertEqual(saved.id, slot.id)
        XCTAssertEqual(saved.component, slot.component)
        XCTAssertEqual(saved.manufacturer, "Airwave")
        XCTAssertEqual(saved.state, slot.state)
        XCTAssertTrue(saved.isBypassed)
    }

    @MainActor
    func testSavedSpatialCheckboxBecomesHostBypassWithoutChangingThePreset() throws {
        let store = try scratchProfiles()
        var slot = EffectSlot(EffectComponent(id: .airwaveSpatial, name: "Spatial", manufacturer: "Airwave"))
        slot.state = try PropertyListSerialization.data(fromPropertyList: [
            "AirwaveSpatial.bypass": true,
            "AirwaveSpatial.bundledPreset": "room",
        ], format: .binary, options: 0)
        try store.save(["headphones": DeviceProfile(name: "Headphones", slots: [slot])])

        let host = HostController(store: store, defaults: try isolatedDefaults(), currentOutput: { throw CocoaError(.fileNoSuchFile) },
                                  availableOutputs: { [] })
        defer { host.shutdown() }
        XCTAssertEqual(host.effectSlot(slot.id, for: "headphones")?.isBypassed, true)
        host.setBypass(slot.id, false, for: "headphones")

        let saved = try XCTUnwrap(store.load()["headphones"]?.slots.first)
        let state = try XCTUnwrap(saved.state)
        let document = try XCTUnwrap(PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any])
        XCTAssertFalse(saved.isBypassed)
        XCTAssertEqual(document["AirwaveSpatial.bypass"] as? Bool, false)
        XCTAssertEqual(document["AirwaveSpatial.bundledPreset"] as? String, "room")
    }

    func testUpdateConfigurationRequiresAHostFeedAndEd25519Key() {
        let key = Data(repeating: 11, count: 32).base64EncodedString()
        XCTAssertNil(HostUpdateConfiguration(feed: nil, publicKey: key))
        XCTAssertNil(HostUpdateConfiguration(feed: "http://example.org/appcast.xml", publicKey: key))
        XCTAssertNil(HostUpdateConfiguration(feed: "https://example.org/appcast.xml", publicKey: "placeholder"))
        XCTAssertEqual(
            HostUpdateConfiguration(feed: "https://example.org/appcast.xml", publicKey: key)?.feed.path,
            "/appcast.xml"
        )
    }

    @MainActor
    func testChangingTheOutputSelectsItsOwnSavedChain() async throws {
        let store = try scratchProfiles()
        let first = OutputDevice(id: 1, uid: "speakers", name: "Speakers", sampleRate: 48_000)
        let second = OutputDevice(id: 2, uid: "headphones", name: "Headphones", sampleRate: 44_100)
        let unavailable = ComponentID(AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: 0x0000FFAA,
            componentManufacturer: 0x00000123, componentFlags: 0, componentFlagsMask: 0
        ))
        let example = EffectComponent(id: unavailable, name: "Uninstalled Audio Unit", manufacturer: "Test")
        let firstSlot = EffectSlot(example)
        let secondSlot = EffectSlot(example)
        try store.save([
            first.uid: DeviceProfile(name: first.name, sampleRate: first.sampleRate, slots: [firstSlot]),
            second.uid: DeviceProfile(name: second.name, sampleRate: second.sampleRate, slots: [secondSlot]),
        ])
        var output = first
        let host = HostController(store: store, defaults: try isolatedDefaults(), currentOutput: { output }, availableOutputs: { [first] })
        defer { host.shutdown() }

        XCTAssertEqual(host.slots, [firstSlot])
        XCTAssertNotNil(host.slotIssues[firstSlot.id])
        host.selectEditingDevice(second.uid)
        XCTAssertEqual(host.outputDevices.first(where: { $0.id == second.uid })?.isConnected, false)
        XCTAssertEqual(host.editingSlots, [secondSlot])
        host.setEditingBypass(secondSlot.id, true)
        XCTAssertEqual(host.slots, [firstSlot])
        XCTAssertEqual(host.outputName, first.name)

        output = second
        try await waitForOutput(host, named: second.name)
        XCTAssertEqual(host.slots.first?.id, secondSlot.id)
        XCTAssertEqual(host.slots.first?.isBypassed, true)
        XCTAssertNotNil(host.slotIssues[secondSlot.id])
        XCTAssertNil(host.slotIssues[firstSlot.id])

        output = first
        try await waitForOutput(host, named: first.name)
        XCTAssertEqual(host.slots, [firstSlot])
        XCTAssertEqual(try store.load()[second.uid]?.slots.first?.isBypassed, true)
    }

    @MainActor
    func testMixerOutputDevicesFollowCoreAudioOrder() async throws {
        let store = try scratchProfiles()
        let defaults = try isolatedDefaults(processing: false)
        let speakers = OutputDevice(id: 1, uid: "speakers", name: "Speakers", sampleRate: 48_000)
        let headphones = OutputDevice(id: 2, uid: "headphones", name: "Headphones", sampleRate: 48_000)
        let bluetooth = OutputDevice(id: 3, uid: "bluetooth", name: "Bluetooth", sampleRate: 48_000)
        var systemOutput = headphones
        var devices = [speakers, headphones, bluetooth]
        let host = HostController(store: store, defaults: defaults,
                                  currentOutput: { systemOutput }, availableOutputs: { devices })
        defer { host.shutdown() }

        XCTAssertEqual(host.connectedOutputDevices.map(\.id), devices.map(\.uid))

        systemOutput = bluetooth
        try await waitForOutput(host, named: bluetooth.name)
        XCTAssertEqual(host.connectedOutputDevices.map(\.id), devices.map(\.uid))
        XCTAssertTrue(host.connectedOutputDevices.last?.isCurrent == true)

        devices = [headphones, speakers, bluetooth]
        try await waitForRoutingEvidence("Mixer updates to Core Audio’s new device order") {
            host.connectedOutputDevices.map(\.id) == devices.map(\.uid)
        }
    }

    @MainActor
    private func waitForOutput(_ host: HostController, named name: String) async throws {
        for _ in 0..<25 {
            if host.outputName == name { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(host.outputName, name)
    }

    @MainActor
    func testAirwaveSpatialRendersAndCanBeInstantiatedTwice() async throws {
        let component = try XCTUnwrap(
            EffectCatalog.discover().first { $0.id == Self.airwaveID },
            "Install Airwave 2.2.0 or later and open it once to register Airwave Spatial."
        )
        let first = try await LiveEffect.load(EffectSlot(component), sampleRate: 48_000, maximumFrames: 4_096)
        let second = try await LiveEffect.load(EffectSlot(component), sampleRate: 48_000, maximumFrames: 4_096)
        XCTAssertNotEqual(first.slotID, second.slotID)
        XCTAssertFalse(first.unit === second.unit)

        let chain = RenderChain()
        let dry = render(chain)
        chain.replace(with: [first])
        let single = render(chain)
        chain.replace(with: [first, second])
        first.unit.reset()
        let doubled = render(chain)
        chain.replace(with: [])
        let bypassed = render(chain)

        XCTAssertEqual(first.stage.failure.load(ordering: .relaxed), noErr)
        XCTAssertEqual(second.stage.failure.load(ordering: .relaxed), noErr)
        XCTAssertTrue(single.allSatisfy(\.isFinite))
        XCTAssertTrue(doubled.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(distance(dry, single), 0.5)
        XCTAssertGreaterThan(distance(single, doubled), 0.5)
        XCTAssertEqual(dry, bypassed)
        first.unit.shouldBypassEffect = true
        var saved = EffectSlot(component)
        saved.state = try XCTUnwrap(first.saveState(previous: nil))
        let restored = try await LiveEffect.load(saved, sampleRate: 48_000, maximumFrames: 4_096)
        XCTAssertTrue(restored.unit.shouldBypassEffect)
        XCTAssertFalse(second.unit.shouldBypassEffect)

        chain.replace(with: [second])
        let peak = render(chain, amplitude: 10).map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.9)
        XCTAssertLessThanOrEqual(peak, 0.98)
        chain.replace(with: [])
        XCTAssertEqual(render(chain), dry)
    }

    @MainActor
    func testAppleAudioUnitCanShareTheChain() async throws {
        let lowpass = ComponentID(AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_LowPassFilter,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
        ))
        let components = EffectCatalog.discover()
        let apple = try XCTUnwrap(components.first { $0.id == lowpass })
        let airwave = try XCTUnwrap(components.first { $0.id == Self.airwaveID })
        let filter = try await LiveEffect.load(EffectSlot(apple), sampleRate: 48_000, maximumFrames: 4_096)
        let spatial = try await LiveEffect.load(EffectSlot(airwave), sampleRate: 48_000, maximumFrames: 4_096)
        let chain = RenderChain()
        let dry = render(chain)
        chain.replace(with: [filter, spatial])
        let processed = render(chain)

        XCTAssertEqual(filter.stage.failure.load(ordering: .relaxed), noErr)
        XCTAssertEqual(spatial.stage.failure.load(ordering: .relaxed), noErr)
        XCTAssertTrue(processed.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(distance(dry, processed), 0.5)
    }

    @MainActor
    func testAppMixerKeepsVolumeWhenMutedAndRestoresItAfterRelaunch() throws {
        let defaults = try isolatedDefaults()
        let id = "test.browser"
        let app = AppMixerApplication(id: id, name: "Browser", icon: nil, bundleID: id,
                                      processIDs: [123], hasActiveOutput: true)
        let mixer = AppMixer(defaults: defaults)
        let now = Date()
        mixer.update([app], now: now)
        XCTAssertEqual(mixer.rows.first?.volume, 100)
        mixer.setVolume(25, for: id)
        mixer.setMuted(true, for: id)
        mixer.update([], now: now.addingTimeInterval(15))
        XCTAssertEqual(mixer.rows.first?.isRecent, true)
        mixer.update([], now: now.addingTimeInterval(60))
        XCTAssertEqual(mixer.rows.first?.isRecent, false)

        let reopened = AppMixer(defaults: defaults)
        XCTAssertEqual(reopened.rows.first?.volume, 25)
        XCTAssertEqual(reopened.rows.first?.isMuted, true)
        reopened.setMuted(false, for: id)
        XCTAssertEqual(reopened.rows.first?.volume, 25)
        XCTAssertEqual(reopened.rows.first?.isMuted, false)
        reopened.reset(id)
        XCTAssertTrue(AppMixer(defaults: defaults).rows.isEmpty)
    }

    @MainActor
    func testAppMixerKeepsPinnedOutputAcrossRelaunchAndClearsItWithoutChangingVolume() throws {
        let defaults = try isolatedDefaults()
        let id = "test.music"
        let mixer = AppMixer(defaults: defaults)
        mixer.update([AppMixerApplication(id: id, name: "Music", icon: nil, bundleID: id,
                                          processIDs: [123], hasActiveOutput: true)])
        XCTAssertNil(mixer.rows.first?.output)

        let headphones = AppMixerOutput(uid: "headphones", name: "Headphones")
        mixer.setOutput(headphones, for: id)
        let saved = try XCTUnwrap(AppMixer(defaults: defaults).rows.first)
        XCTAssertEqual(saved.output, headphones)
        XCTAssertTrue(saved.isAdjusted)
        XCTAssertFalse(saved.isRecent)
        XCTAssertEqual(saved.volume, 100)

        let reopened = AppMixer(defaults: defaults)
        reopened.setVolume(45, for: id)
        reopened.setOutput(nil, for: id)
        let following = try XCTUnwrap(AppMixer(defaults: defaults).rows.first)
        XCTAssertNil(following.output)
        XCTAssertEqual(following.volume, 45)
    }

    @MainActor
    func testPinnedMusicKeepsItsLevelThroughFallbackAndReconnect() throws {
        let defaults = try isolatedDefaults()
        let mixer = AppMixer(defaults: defaults)
        let music = AppMixerApplication(
            id: "music", name: "Music", icon: nil, bundleID: nil,
            processIDs: [123], hasActiveOutput: true)
        let call = AppMixerApplication(
            id: "call", name: "Call", icon: nil, bundleID: nil,
            processIDs: [456], hasActiveOutput: true)
        let pin = AppMixerOutput(uid: "headphones", name: "Headphones")
        mixer.update([music, call])
        mixer.setVolume(25, for: music.id)
        mixer.setOutput(pin, for: music.id)

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        buffer.frameLength = 1
        let samples = try XCTUnwrap(buffer.floatChannelData)
        samples[0][0] = 1
        samples[1][0] = -1
        func check(_ devices: Set<String>, system: String, separate: Bool, line: UInt = #line) throws {
            let plan = mixer.routing(to: devices, systemOutputUID: system)
            let remote = plan.pinned[pin.uid] ?? []
            XCTAssertEqual(plan.system.flatMap(\.processIDs).sorted(), separate ? [456] : [123, 456], line: line)
            XCTAssertEqual(remote.flatMap(\.processIDs), separate ? [123] : [], line: line)
            XCTAssertEqual(plan.adjustedProcessIDs, [123], line: line)
            XCTAssertEqual(mixer.rows.first { $0.id == music.id }?.output, pin, line: line)

            let source = try XCTUnwrap((separate ? remote : plan.system).first { $0.processIDs == [123] }, line: line)
            let tap = StereoTapInput(
                left: BufferChannel(buffer: 0, offset: 0, stride: 1),
                right: BufferChannel(buffer: 1, offset: 0, stride: 1), gain: source.gain)
            var left: Float = 0
            var right: Float = 0
            let input = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            XCTAssertTrue(tap.mix(from: input, into: &left, &right, frames: 1, gainStep: 1), line: line)
            XCTAssertEqual(left, 0.25, line: line)
            XCTAssertEqual(right, -0.25, line: line)
        }
        try check(["speakers", pin.uid], system: "speakers", separate: true)
        try check(["speakers"], system: "speakers", separate: false)
        try check(["speakers", pin.uid], system: pin.uid, separate: false)
        try check(["speakers", pin.uid], system: "speakers", separate: true)
    }

    @MainActor
    func testSystemSoundsKeepTheirAdjustmentWithTheFriendlyLabel() throws {
        let defaults = try isolatedDefaults()
        for id in ["systemsoundserverd", "/usr/sbin/systemsoundserverd"] {
            let mixer = AppMixer(defaults: defaults)
            mixer.update([AppMixerApplication(id: id, name: "systemsoundserverd", icon: nil, bundleID: nil,
                                              processIDs: [123], hasActiveOutput: true)])
            XCTAssertEqual(mixer.rows.first?.name, "System Sounds")
            XCTAssertNotNil(mixer.rows.first?.icon)
            mixer.setVolume(40, for: id)

            let reopened = AppMixer(defaults: defaults)
            let saved = try XCTUnwrap(reopened.rows.first)
            XCTAssertEqual(saved.id, id)
            XCTAssertEqual(saved.name, "System Sounds")
            XCTAssertEqual(saved.volume, 40)
            XCTAssertFalse(saved.isRecent)
            reopened.reset(id)
        }
    }

    @MainActor
    func testAppMixerKeepsPlaybackRouteAcrossUnityGain() throws {
        let defaults = try isolatedDefaults()
        let app = AppMixerApplication(id: "test.browser", name: "Browser", icon: nil, bundleID: nil,
                                      processIDs: [123], hasActiveOutput: true)
        let mixer = AppMixer(defaults: defaults)
        let idle = mixer.sources
        let now = Date()
        XCTAssertFalse(mixer.requiresRouting)
        mixer.update([app], now: now)
        XCTAssertTrue(mixer.requiresRouting, "The mixer needs a route even with every app at 100%.")
        let route = mixer.sources
        XCTAssertTrue(route.contains { $0.processIDs == app.processIDs }, "Prepare the app tap while its volume is 100%.")
        mixer.setVolume(70, for: app.id)
        XCTAssertEqual(mixer.rows.first?.volume, 70)
        let reducedRoute = mixer.sources
        XCTAssertEqual(reducedRoute, route, "Lowering 100% must not change the live tap plan.")
        mixer.setVolume(100, for: app.id)
        XCTAssertEqual(mixer.rows.first?.isAdjusted, false)
        XCTAssertEqual(mixer.sources, reducedRoute, "Returning to 100% must not change the live tap plan.")
        XCTAssertTrue(AppMixer(defaults: defaults).rows.isEmpty, "Unity gain is not a saved adjustment.")

        let other = AppMixerApplication(id: "test.music", name: "Music", icon: nil, bundleID: nil,
                                        processIDs: [456], hasActiveOutput: true)
        mixer.update([app, other], now: now)
        XCTAssertEqual(mixer.sources.count, route.count)
        XCTAssertTrue(zip(mixer.sources, route).allSatisfy { $0.sharesTap(with: $1) },
                      "A newly playing app can take a spare tap on the existing route.")
        mixer.update([], now: now.addingTimeInterval(60))
        XCTAssertFalse(mixer.requiresRouting)
        XCTAssertEqual(mixer.sources, idle, "Idle taps are reusable and the mixer can return to native playback.")
    }

    func testGainRampFinishesBetweenSamplesOfAnOddSizedBlock() {
        let frames = 7
        let gain = AppMixerGain(0)
        for stride in [1, 2] {
            gain.set(0)
            let left = BufferChannel(buffer: 0, offset: 0, stride: stride)
            let right = BufferChannel(buffer: stride == 1 ? 1 : 0, offset: stride - 1, stride: stride)
            let tap = StereoTapInput(left: left, right: right, gain: gain)
            let list = AudioBufferList.allocate(maximumBuffers: 2)
            defer { list.unsafeMutablePointer.deallocate() }
            list.count = 2 / stride
            let data = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
            defer { data.deallocate() }
            for index in 0..<list.count {
                list[index] = AudioBuffer(mNumberChannels: UInt32(stride), mDataByteSize: UInt32(frames * stride * 4),
                                          mData: data.advanced(by: index * frames * stride))
            }
            for frame in 0..<frames {
                data[frame * stride] = 1
                data[(stride == 1 ? frames : 1) + frame * stride] = -2
            }
            let blocks: [(target: Float, levels: [Float])] = [
                (1, [0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875]),
                (1, [1, 1, 1, 1, 1, 1, 1]),
                (0.5, [0.875, 0.75, 0.625, 0.5, 0.5, 0.5, 0.5])
            ]
            for (target, expected) in blocks {
                gain.set(target)
                var mixedL = [Float](repeating: 0.5, count: frames)
                var mixedR = mixedL
                XCTAssertTrue(tap.mix(from: list, into: &mixedL, &mixedR, frames: frames, gainStep: 0.125))
                XCTAssertEqual(mixedL, expected.map { 0.5 + $0 })
                XCTAssertEqual(mixedR, expected.map { 0.5 - 2 * $0 })
            }
        }
    }

    @MainActor
    func testCaptureCheckKeepsHostResponsiveWhileCoreAudioWaits() async throws {
        let defaults = try isolatedDefaults(processing: false)
        let output = OutputDevice(id: 42, uid: "speakers", name: "Speakers", sampleRate: 48_000)
        let host = HostController(
            store: try scratchProfiles(),
            defaults: defaults, currentOutput: { output }, availableOutputs: { [output] },
            makeVerificationRoute: { _, _, _ in
                XCTAssertFalse(Thread.isMainThread, "The HAL can wait for permission or a device on this call.")
                Thread.sleep(forTimeInterval: 0.25)
                throw SystemAudioRouteError.permissionDenied
            }
        )
        defer { host.shutdown() }

        host.checkCapturePermission()
        XCTAssertEqual(host.captureCheck, .checking, "Starting the audio test must return before Core Audio answers.")
        let deadline = Date().addingTimeInterval(2)
        while host.captureCheck == .checking, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(host.captureCheck, .failed(SystemAudioRouteError.permissionDenied.localizedDescription))
    }

    @MainActor
    func testLiveAirwaveRoute() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            environment["SYSTEM_AUDIO_HOST_LIVE"] == "1",
            "Set TEST_RUNNER_SYSTEM_AUDIO_HOST_LIVE=1 for the live output test.")
        let output = try SystemAudioRoute.currentOutput()
        let component = try XCTUnwrap(EffectCatalog.discover().first { $0.id == Self.airwaveID })
        let effect = try await LiveEffect.load(
            EffectSlot(component), sampleRate: output.sampleRate, maximumFrames: SystemAudioRoute.maximumFrames
        )
        let chain = RenderChain()
        chain.replace(with: [effect])

        let detector = LiveRouteDetector(chain: nil)
        let verification = try SystemAudioRoute(output: output, verification: true, render: detector.render)
        try verification.start()
        defer { verification.stop() }
        await playUntil { detector.captured.load(ordering: .relaxed) }
        XCTAssertTrue(detector.captured.load(ordering: .relaxed), "The unmuted tap did not capture afplay.")
        XCTAssertTrue(verification.stop())
        try XCTSkipUnless(detector.captured.load(ordering: .relaxed), "Capture access is required to test the muted route.")

        let processed = LiveRouteDetector(chain: chain)
        let route = try SystemAudioRoute(output: output, render: processed.render)
        try route.start()
        defer { route.stop() }
        await playUntil(timeout: 8) { processed.changed.load(ordering: .relaxed) }
        if let frames = try? HAL.read(kAudioDevicePropertyBufferFrameSize, of: output.id, as: UInt32.self) {
            print(String(format: "%@ at %.0f Hz, device buffer %u frames (%.2f ms), AU reports %.2f ms latency",
                         output.name, output.sampleRate, frames, 1000 * Double(frames) / output.sampleRate,
                         1000 * effect.unit.latency))
        }
        XCTAssertTrue(processed.captured.load(ordering: .relaxed))
        XCTAssertTrue(processed.changed.load(ordering: .relaxed), "Airwave must change the signal written to the output.")
        XCTAssertEqual(effect.stage.failure.load(ordering: .relaxed), noErr)
        XCTAssertFalse(route.hasIOFailure)
        XCTAssertTrue(route.stop())
        XCTAssertEqual(try SystemAudioRoute.currentOutput(), output)
    }

    @MainActor
    func testLiveMixerSeparatesTwoSourcesBeforeAirwave() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SYSTEM_AUDIO_HOST_LIVE"] == "1",
            "Set TEST_RUNNER_SYSTEM_AUDIO_HOST_LIVE=1 for the live mixer test.")
        let output = try SystemAudioRoute.currentOutput()
        let scratch = try scratchDirectory()
        let firstTone = 1_125.0
        let secondTone = 3_000.0
        let firstFile = try tone(firstTone, to: scratch.appending(path: "first.wav"))
        let secondFile = try tone(secondTone, to: scratch.appending(path: "second.wav"))
        let fixtureBundleID = "com.southneuhof.SystemAudioHost.LiveTone"
        let executable = try toneApplication(in: scratch, bundleID: fixtureBundleID)
        var first: Process?
        defer { if let first { stop(first) } }
        let second = try play(secondFile)
        defer { stop(second) }

        let component = try XCTUnwrap(EffectCatalog.discover().first { $0.id == Self.airwaveID })
        let effect = try await LiveEffect.load(
            EffectSlot(component), sampleRate: output.sampleRate, maximumFrames: SystemAudioRoute.maximumFrames
        )
        let chain = RenderChain()
        chain.replace(with: [effect])
        let detector = MixerToneDetector(firstTone, secondTone, sampleRate: output.sampleRate, chain: chain)
        let defaults = try isolatedDefaults()
        let mixer = AppMixer(defaults: defaults)
        mixer.update([AppMixerApplication(id: fixtureBundleID, name: "Live Tone", icon: nil,
                                          bundleID: fixtureBundleID, processIDs: [], hasActiveOutput: true)])
        let route = try SystemAudioRoute(output: output, appSources: mixer.sources, render: detector.render)
        try route.start()
        defer { route.stop() }
        let catalog = AudioApplicationCatalog()
        var lastIDs: [AudioObjectID] = []
        var retargetError: Error?
        catalog.startWatching {
            guard let apps = catalog.scan(output: output) else { return }
            let fixture = apps.filter { $0.id == fixtureBundleID }
            let ids = fixture.first?.processIDs.sorted() ?? []
            guard ids != lastIDs else { return }
            do {
                mixer.update(fixture)
                let keptRoute = try route.retarget(to: mixer.sources)
                XCTAssertTrue(keptRoute)
                lastIDs = ids
            } catch {
                retargetError = error
            }
        }
        defer { catalog.stopWatching() }
        _ = try await waitForTones(detector, phase: "before the adjusted app starts") { $0 < 0.001 && $1 > 0.002 }
        let initialProcess = try play(firstFile, executable: executable)
        first = initialProcess
        let initialID = try await waitForPlayback(initialProcess)
        for _ in 0..<50 where !lastIDs.contains(initialID) {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(lastIDs.contains(initialID), "The fixture must be on its own tap before changing its gain.")
        _ = try await waitForTones(detector, phase: "both apps at full gain") { $0 > 0.0045 && $1 > 0.0045 }
        var baselineFirst: [Double] = []
        var baselineSecond: [Double] = []
        for _ in 0..<9 {
            try await Task.sleep(for: .milliseconds(60))
            baselineFirst.append(detector.first.load(ordering: .relaxed))
            baselineSecond.append(detector.second.load(ordering: .relaxed))
        }
        let initial = (baselineFirst.sorted()[4], baselineSecond.sorted()[4])
        let liveSources = mixer.sources
        mixer.setVolume(25, for: fixtureBundleID)
        XCTAssertEqual(mixer.sources, liveSources)
        _ = try await waitForTones(detector, phase: "25% of \(initial.0)") {
            abs($0 / initial.0 - 0.25) < 0.09 && abs($1 / initial.1 - 1) < 0.22
        }
        mixer.setVolume(100, for: fixtureBundleID)
        XCTAssertEqual(mixer.sources, liveSources)
        _ = try await waitForTones(detector, phase: "return to 100% of \(initial)") {
            abs($0 / initial.0 - 1) < 0.22 && abs($1 / initial.1 - 1) < 0.22
        }
        mixer.setMuted(true, for: fixtureBundleID)
        _ = try await waitForTones(detector, phase: "mute") { $0 < initial.0 * 0.1 && abs($1 / initial.1 - 1) < 0.22 }
        stop(try XCTUnwrap(first))
        detector.watchFirstPeak.store(true, ordering: .relaxed)
        let replacement = try play(firstFile, executable: executable)
        first = replacement
        let replacementID = try await waitForPlayback(replacement)
        try await Task.sleep(for: .milliseconds(600))
        detector.watchFirstPeak.store(false, ordering: .relaxed)
        XCTAssertNil(retargetError)
        XCTAssertTrue(lastIDs.contains(replacementID), "The relaunched app should rejoin its existing mixer channel.")
        XCTAssertLessThan(detector.firstPeak.load(ordering: .relaxed), initial.0 * 0.2,
                          "A new process in the muted app must stay muted from its first buffer.")
        mixer.setMuted(false, for: fixtureBundleID)
        _ = try await waitForTones(detector, phase: "unmute") {
            abs($0 / initial.0 - 1) < 0.22 && abs($1 / initial.1 - 1) < 0.22
        }
        XCTAssertTrue(detector.effectChanged.load(ordering: .relaxed))
        XCTAssertEqual(effect.stage.failure.load(ordering: .relaxed), noErr)
        XCTAssertFalse(route.hasIOFailure)
        XCTAssertTrue(route.stop())
        XCTAssertEqual(try SystemAudioRoute.currentOutput(), output)
    }

    @MainActor
    func testLivePinnedAppsSplitEffectsAndFollowDeviceHandoffs() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SYSTEM_AUDIO_HOST_LIVE"] == "1" && environment["SYSTEM_AUDIO_HOST_DUAL_OUTPUT"] == "1",
                          "Opt in to the two-output hardware test with both SYSTEM_AUDIO_HOST_LIVE and SYSTEM_AUDIO_HOST_DUAL_OUTPUT.")
        let devices = SystemAudioRoute.availableOutputs()
        let speakers = try XCTUnwrap(devices.first { $0.name == "MacBook Air Speakers" })
        let headphones = try XCTUnwrap(devices.first { $0.name == "EARPUMP TWS 2" })
        let bluetooth = environment["SYSTEM_AUDIO_HOST_BLUETOOTH_HELPER"]
        let address = try XCTUnwrap(headphones.uid.split(separator: ":").first.map(String.init))
        let originalAudioDefaults = try audioDefaults()
        var disconnectedHeadphones = false
        defer {
            if disconnectedHeadphones, let bluetooth {
                try? runBluetoothHelper(bluetooth, action: "connect", address: address)
            }
            do {
                try restoreAudioDefaults(originalAudioDefaults)
            } catch {
                XCTFail("Restore the original macOS sound settings: \(error)")
            }
        }
        try setAudioDefault(kAudioHardwarePropertyDefaultOutputDevice, to: speakers.id)
        try await waitForRoutingEvidence("macOS selected the Mac speakers") {
            (try? SystemAudioRoute.currentOutput().uid) == speakers.uid
        }

        let scratch = try scratchDirectory()
        let defaults = try isolatedDefaults()
        let store = ProfileStore(url: scratch.appending(path: "profiles.plist"))
        var equalizer = EffectSlot(EffectComponent(id: .airwaveEqualizer, name: "Equalizer", manufacturer: "Airwave"))
        equalizer.state = try PropertyListSerialization.data(
            fromPropertyList: EqualizerAUState.document(
                preset: .init(name: "Routing test", legacyText: "Preamp: -9 dB"), context: nil
            ), format: .binary, options: 0
        )
        equalizer.isBypassed = true
        var spatial = EffectSlot(EffectComponent(id: .airwaveSpatial, name: "Spatial", manufacturer: "Airwave"))
        spatial.state = try PropertyListSerialization.data(
            fromPropertyList: ["AirwaveSpatial.bundledPreset": "room"], format: .binary, options: 0
        )
        spatial.isBypassed = true
        try store.save([headphones.uid: DeviceProfile(name: headphones.name, sampleRate: headphones.sampleRate,
                                                      slots: [equalizer, spatial])])

        let musicID = "com.southneuhof.SystemAudioHost.LiveMusic"
        let browserID = "com.southneuhof.SystemAudioHost.LiveBrowser"
        let musicFrequency = 1125.0
        let browserFrequency = 3000.0
        var monitors: [String: MixerToneDetector] = [:]
        var exposeHeadphones = true
        let host = HostController(
            store: store, defaults: defaults, availableOutputs: {
                SystemAudioRoute.availableOutputs().filter { exposeHeadphones || $0.uid != headphones.uid }
            }, makePlaybackRoute: { configuration, chain in
                let output = configuration.output
                let monitor = MixerToneDetector(musicFrequency, browserFrequency, sampleRate: output.sampleRate, chain: chain)
                let route = try configuration.makeRoute(capturedRender: monitor.renderCaptured, render: monitor.render)
                monitors[output.uid] = monitor
                return route
            }
        )
        defer { host.shutdown() }

        let musicExecutable = try toneApplication(in: scratch.appending(path: "music"), bundleID: musicID)
        let browserExecutable = try toneApplication(in: scratch.appending(path: "browser"), bundleID: browserID)
        let music = try play(tone(musicFrequency, to: scratch.appending(path: "music.caf"), seconds: 145),
                             executable: musicExecutable)
        defer { stop(music) }
        let browser = try play(tone(browserFrequency, to: scratch.appending(path: "browser.caf"), seconds: 145),
                               executable: browserExecutable)
        defer { stop(browser) }

        func musicRow() -> AppMixerRow? { host.mixerRows.first { $0.id == musicID } }
        func splitTones() -> Bool {
            guard let speaker = monitors[speakers.uid], let headphone = monitors[headphones.uid] else { return false }
            return speaker.outputFirst.load(ordering: .relaxed) < 0.0008
                && speaker.outputSecond.load(ordering: .relaxed) > 0.003
                && headphone.first.load(ordering: .relaxed) > 0.003
                && headphone.outputSecond.load(ordering: .relaxed) < 0.0008
        }
        func speakerStaysDry() -> Bool {
            guard let signal = monitors[speakers.uid] else { return false }
            return signal.outputSecond.load(ordering: .relaxed) > 0.003
                && signal.renderDifference.load(ordering: .relaxed) < 0.00001
        }

        func verify(_ description: String, timeout: TimeInterval = 10, matching: () -> Bool) async throws {
            do {
                try await waitForRoutingEvidence(description, timeout: timeout, matching: matching)
            } catch {
                print("Airwave routing status: \(host.status). System output: \(host.outputName).")
                for (uid, signal) in monitors {
                    let musicInput = signal.first.load(ordering: .relaxed)
                    let renderedMusic = signal.outputFirst.load(ordering: .relaxed)
                    let renderedBrowser = signal.outputSecond.load(ordering: .relaxed)
                    let difference = signal.renderDifference.load(ordering: .relaxed)
                    print("\(uid) music input \(musicInput), rendered music \(renderedMusic), rendered browser \(renderedBrowser), render difference \(difference).")
                }
                throw error
            }
        }

        try await verify("both fixtures play through the system output", timeout: 60) {
            guard let signal = monitors[speakers.uid] else { return false }
            return musicRow() != nil && host.mixerRows.contains { $0.id == browserID }
                && signal.outputFirst.load(ordering: .relaxed) > 0.003
                && signal.outputSecond.load(ordering: .relaxed) > 0.003
        }
        host.setAppOutput(headphones.uid, for: musicID)
        host.setAppOutput(speakers.uid, for: browserID)
        try await verify("the App Mixer plays the two apps on different devices") {
            splitTones() && (monitors[headphones.uid]?.outputFirst.load(ordering: .relaxed) ?? 0) > 0.003
        }
        XCTAssertEqual(musicRow()?.output?.uid, headphones.uid)
        XCTAssertNil(try host.appOutputFallback(for: XCTUnwrap(musicRow())))
        let dryTone = try XCTUnwrap(monitors[headphones.uid]).outputFirst.load(ordering: .relaxed)

        host.setAppMuted(true, for: musicID)
        try await verify("muting music leaves the browser on the speakers") {
            speakerStaysDry() && (monitors[headphones.uid]?.outputFirst.load(ordering: .relaxed) ?? 1) < 0.0008
        }
        host.setAppMuted(false, for: musicID)
        try await verify("unmuting music restores it on the headphones") {
            splitTones() && (monitors[headphones.uid]?.outputFirst.load(ordering: .relaxed) ?? 0) > 0.003
        }

        host.setBypass(equalizer.id, false, for: headphones.uid)
        try await verify("Airwave Equalizer attenuates only the headphone mix") {
            guard let signal = monitors[headphones.uid] else { return false }
            let ratio = signal.outputFirst.load(ordering: .relaxed) / dryTone
            return splitTones() && speakerStaysDry() && (0.27...0.44).contains(ratio)
        }
        host.setBypass(equalizer.id, true, for: headphones.uid)
        try await verify("bypassing Equalizer restores the dry headphone mix") {
            splitTones() && (monitors[headphones.uid]?.renderDifference.load(ordering: .relaxed) ?? 1) < 0.00001
        }
        host.setBypass(spatial.id, false, for: headphones.uid)
        try await verify("Airwave Spatial renders only on the headphone mix") {
            guard let signal = monitors[headphones.uid] else { return false }
            return splitTones() && speakerStaysDry()
                && signal.outputFirst.load(ordering: .relaxed) > 0.0003
                && signal.renderDifference.load(ordering: .relaxed) > 0.0006
        }
        host.setBypass(equalizer.id, false, for: headphones.uid)

        let handoff = bluetooth == nil ? "discovery fallback" : "physical Bluetooth fallback"
        if let bluetooth {
            disconnectedHeadphones = true
            try await Task.detached { try runBluetoothHelper(bluetooth, action: "disconnect", address: address) }.value
        } else {
            exposeHeadphones = false
        }
        try await verify("both apps are on the speakers during \(handoff)", timeout: 18) {
            guard let row = musicRow(), let signal = monitors[speakers.uid] else { return false }
            return row.output?.uid == headphones.uid && host.appOutputFallback(for: row) == speakers.name
                && signal.outputFirst.load(ordering: .relaxed) > 0.003 && speakerStaysDry()
        }

        if let bluetooth {
            try await Task.detached { try runBluetoothHelper(bluetooth, action: "connect", address: address) }.value
            disconnectedHeadphones = false
        } else {
            exposeHeadphones = true
        }
        try await verify("the saved pin restores processed audio to the headphones", timeout: 24) {
            guard let row = musicRow(), let signal = monitors[headphones.uid] else { return false }
            return row.output?.uid == headphones.uid && host.appOutputFallback(for: row) == nil
                && splitTones() && speakerStaysDry()
                && signal.outputFirst.load(ordering: .relaxed) > 0.0001
                && signal.renderDifference.load(ordering: .relaxed) > 0.0006
        }
        XCTAssertTrue(music.isRunning)
        XCTAssertTrue(browser.isRunning)
    }

    @MainActor
    func testLiveOutputHandoffsPreserveAppAttenuation() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SYSTEM_AUDIO_HOST_LIVE"] == "1" && environment["SYSTEM_AUDIO_HOST_DUAL_OUTPUT"] == "1",
                          "Opt in to two-output hardware testing.")
        let devices = SystemAudioRoute.availableOutputs()
        let headphones = try XCTUnwrap(devices.first { $0.name == "EARPUMP TWS 2" })
        let current = try SystemAudioRoute.currentOutput()
        let primary = current.uid == headphones.uid
            ? try XCTUnwrap(devices.first { $0.name == "External Headphones" } ??
                            devices.first { $0.name == "MacBook Air Speakers" })
            : current
        let original = try audioDefaults()
        defer {
            do { try restoreAudioDefaults(original) }
            catch { XCTFail("Restore the original macOS sound settings: \(error)") }
        }
        try setAudioDefault(kAudioHardwarePropertyDefaultOutputDevice, to: primary.id)
        try await waitForRoutingEvidence("macOS selected \(primary.name)") {
            (try? SystemAudioRoute.currentOutput().uid) == primary.uid
        }

        let scratch = try scratchDirectory()
        let defaults = try isolatedDefaults()
        let fixtureID = "com.southneuhof.SystemAudioHost.HandoffTone"
        let frequency = 1125.0
        let toneFile = try tone(frequency, to: scratch.appending(path: "handoff.caf"), seconds: 36)
        let tonePlayer = try toneApplication(in: scratch, bundleID: fixtureID)

        let player = try play(toneFile, executable: tonePlayer)
        defer { stop(player) }
        let process = try await waitForPlayback(player)
        func hasRunningDeviceIndependentMute() throws -> Bool {
            let system = AudioObjectID(kAudioObjectSystemObject)
            let taps = try HAL.readIDs(kAudioHardwarePropertyTapList, of: system, scope: kAudioObjectPropertyScopeGlobal)
            let muteTapUIDs: Set<String> = Set(taps.compactMap { id in
                guard let tap = try? HAL.read(kAudioTapPropertyDescription, of: id,
                                              as: Unmanaged<CATapDescription>.self).takeRetainedValue(),
                      !tap.isExclusive, tap.deviceUID == nil, tap.processes.contains(process),
                      tap.muteBehavior != .unmuted else { return nil }
                return try? HAL.string(kAudioTapPropertyUID, of: id)
            })
            return try HAL.deviceIDs().contains { id in
                guard (try? HAL.read(kAudioDevicePropertyDeviceIsRunning, of: id, as: UInt32.self)) == 1,
                      (try? HAL.channelWidths(of: id, scope: kAudioObjectPropertyScopeOutput).isEmpty) == true,
                      let list = try? HAL.read(kAudioAggregateDevicePropertyTapList, of: id,
                                               as: Unmanaged<CFArray>.self).takeRetainedValue(),
                      let uids = list as? [String] else { return false }
                return !muteTapUIDs.isDisjoint(with: uids)
            }
        }

        var meters: [String: MixerToneDetector] = [:]
        var observed: [MixerToneDetector] = []
        var handoff: String?
        let host = HostController(
            store: ProfileStore(url: scratch.appending(path: "profiles.plist")), defaults: defaults,
            makePlaybackRoute: { configuration, chain in
                if let handoff {
                    XCTAssertTrue(try hasRunningDeviceIndependentMute(), "A device-independent mute tap is running while preparing \(handoff).")
                }
                let meter = MixerToneDetector(frequency, 3000, sampleRate: configuration.output.sampleRate,
                                              chain: chain, window: 256)
                meter.watchFirstPeak.store(handoff != nil, ordering: .relaxed)
                meters[configuration.output.uid] = meter
                if handoff != nil { observed.append(meter) }
                return try configuration.makeRoute(capturedRender: meter.renderCaptured, render: meter.render)
            }
        )
        defer { host.shutdown() }
        do {
            try await waitForRoutingEvidence("the reference tone is rendered on \(primary.name)") {
                host.mixerRows.contains { $0.id == fixtureID } &&
                    (meters[primary.uid]?.outputFirst.load(ordering: .relaxed) ?? 0) > 0.0008
            }
        } catch {
            let devices = try? HAL.readIDs(kAudioProcessPropertyDevices, of: process, scope: kAudioObjectPropertyScopeOutput)
            print("Airwave status: \(host.status). Tone devices: \(devices ?? []). Rendered reference: \(meters[primary.uid]?.outputFirst.load(ordering: .relaxed) ?? 0).")
            throw error
        }
        let baseline = try XCTUnwrap(meters[primary.uid]).outputFirst.load(ordering: .relaxed)
        let volume: Double = 33
        let gain = volume / 100
        host.setAppVolume(volume, for: fixtureID)
        try await waitForRoutingEvidence("Airwave renders the tone at the selected volume") {
            abs((meters[primary.uid]?.outputFirst.load(ordering: .relaxed) ?? 0) / baseline - gain) < 0.08
        }

        func checkHandoff(_ description: String, destination: OutputDevice, change: () throws -> Void) async throws {
            handoff = description
            observed = Array(meters.values)
            for meter in observed {
                meter.firstPeak.store(0, ordering: .relaxed)
                meter.watchFirstPeak.store(true, ordering: .relaxed)
            }
            defer {
                handoff = nil
                for meter in observed { meter.watchFirstPeak.store(false, ordering: .relaxed) }
            }
            try change()
            XCTAssertTrue(try hasRunningDeviceIndependentMute(), "A device-independent mute tap is running immediately after \(description).")
            try await waitForRoutingEvidence(description) {
                abs((meters[destination.uid]?.outputFirst.load(ordering: .relaxed) ?? 0) / baseline - gain) < 0.10
            }
            let peak = observed.map { $0.firstPeak.load(ordering: .relaxed) / baseline }.max() ?? 0
            print("Handoff \(description): peak \(peak) of the full-volume reference")
            XCTAssertLessThan(peak, 0.55, description)
        }

        try await checkHandoff("app moves from \(primary.name) to \(headphones.name)", destination: headphones) {
            host.setAppOutput(headphones.uid, for: fixtureID)
        }
        try await checkHandoff("app returns from \(headphones.name) to \(primary.name)", destination: primary) {
            host.setAppOutput(nil, for: fixtureID)
        }
        try await checkHandoff("macOS moves the system output to \(headphones.name)", destination: headphones) {
            try setAudioDefault(kAudioHardwarePropertyDefaultOutputDevice, to: headphones.id)
        }
        try await checkHandoff("macOS returns the system output to \(primary.name)", destination: primary) {
            try setAudioDefault(kAudioHardwarePropertyDefaultOutputDevice, to: primary.id)
        }
        host.setEnabled(false)
        XCTAssertFalse(try hasRunningDeviceIndependentMute(), "Bypass stops reading the mute tap.")
    }

    @MainActor
    private func waitForRoutingEvidence(_ description: String, timeout: TimeInterval = 10,
                                        matching: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var consecutive = 0
        while Date() < deadline {
            consecutive = matching() ? consecutive + 1 : 0
            if consecutive == 3 {
                print("Airwave routing verified: \(description)")
                return
            }
            try await Task.sleep(for: .milliseconds(75))
        }
        throw RoutingEvidenceMissing(description: description)
    }

    private func tone(_ frequency: Double, to url: URL, seconds: Int = 24) throws -> URL {
        let rate = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<Int(buffer.frameLength) { channel[i] = 0.008 * Float(sin(2 * .pi * frequency * Double(i) / rate)) }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for _ in 0..<seconds { try file.write(from: buffer) }
        return url
    }

    private func toneApplication(in root: URL, bundleID: String) throws -> URL {
        let app = root.appending(path: "Live Tone.app")
        let executable = app.appending(path: "Contents/MacOS/Tone")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/afplay"), to: executable)
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": bundleID, "CFBundleName": "Live Tone", "CFBundleExecutable": "Tone",
            "CFBundlePackageType": "APPL", "LSUIElement": true,
        ], format: .xml, options: 0)
        try info.write(to: app.appending(path: "Contents/Info.plist"))
        let sign = Process()
        sign.executableURL = URL(filePath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", app.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        return executable
    }

    private func play(_ file: URL, executable: URL = URL(filePath: "/usr/bin/afplay")) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = [file.path]
        try process.run()
        return process
    }

    private func stop(_ process: Process) {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    private func waitForPlayback(_ process: Process) async throws -> AudioObjectID {
        for _ in 0..<50 {
            if let id = try? HAL.processID(process.processIdentifier),
               (try? HAL.read(kAudioProcessPropertyIsRunningOutput, of: id, as: UInt32.self)) == 1 { return id }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw XCTSkip("The test sound could not start playing.")
    }

    private func waitForTones(_ detector: MixerToneDetector, phase: String,
                              matching: (Double, Double) -> Bool) async throws -> (Double, Double) {
        var levels = (0.0, 0.0)
        var consecutive = 0
        for _ in 0..<125 {
            try await Task.sleep(for: .milliseconds(40))
            levels = (detector.first.load(ordering: .relaxed), detector.second.load(ordering: .relaxed))
            consecutive = matching(levels.0, levels.1) ? consecutive + 1 : 0
            if consecutive == 3 { return levels }
        }
        XCTFail("Expected app gains were not rendered at \(phase). Last tone levels: \(levels)")
        throw CocoaError(.fileReadUnknown)
    }

    @MainActor
    private func playUntil(timeout: TimeInterval = 24, condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() {
            let playback = Process()
            playback.executableURL = URL(filePath: "/usr/bin/afplay")
            playback.arguments = ["-v", "0.025", "/System/Library/Sounds/Glass.aiff"]
            guard (try? playback.run()) != nil else { return }
            while playback.isRunning, !condition(), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if playback.isRunning { playback.terminate() }
            playback.waitUntilExit()
            if !condition() { try? await Task.sleep(for: .milliseconds(200)) }
        }
    }

    private func render(_ chain: RenderChain, amplitude: Float = 0.15) -> [Float] {
        let frames = 256
        let blocks = 42
        let input = (0..<frames).map { sin(Float($0) * 0.32) * amplitude }
        let opposite = input.map { $0 * -0.6 }
        var left = [Float](repeating: 0, count: frames)
        var right = left
        var result: [Float] = []
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        for block in 0..<blocks {
            time.mSampleTime = Double(block * frames)
            chain.render(&time, input, opposite, &left, &right, UInt32(frames))
            result.append(contentsOf: left)
            result.append(contentsOf: right)
        }
        return result
    }

    private func distance(_ first: [Float], _ second: [Float]) -> Float {
        zip(first, second).reduce(0) { $0 + abs($1.0 - $1.1) }
    }
}

private struct RoutingEvidenceMissing: LocalizedError {
    let description: String
    var errorDescription: String? { "No stable audio evidence that \(description)." }
}

private struct AudioDefault {
    let selector: AudioObjectPropertySelector
    let uid: String
}

private func audioDefaults() throws -> [AudioDefault] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    return try [
        kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice,
        kAudioHardwarePropertyDefaultInputDevice,
    ].compactMap { selector in
        let id = try HAL.read(selector, of: system, as: AudioDeviceID.self)
        guard id != kAudioObjectUnknown else { return nil }
        return AudioDefault(selector: selector, uid: try HAL.string(kAudioDevicePropertyDeviceUID, of: id))
    }
}

private func restoreAudioDefaults(_ settings: [AudioDefault]) throws {
    let system = AudioObjectID(kAudioObjectSystemObject)
    for setting in settings {
        guard let id = try HAL.deviceIDs().first(where: { (try? HAL.string(kAudioDevicePropertyDeviceUID, of: $0)) == setting.uid }) else {
            throw RoutingEvidenceMissing(description: "the original sound device \(setting.uid) is available")
        }
        if try HAL.read(setting.selector, of: system, as: AudioDeviceID.self) != id {
            try setAudioDefault(setting.selector, to: id)
        }
    }
}

private func setAudioDefault(_ selector: AudioObjectPropertySelector, to id: AudioDeviceID) throws {
    var property = HAL.address(selector)
    var device = id
    try HAL.check(AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil,
                                             UInt32(MemoryLayout<AudioDeviceID>.size), &device),
                  "Select macOS sound device")
}

private func runBluetoothHelper(_ path: String, action: String, address: String) throws {
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: path)
    helper.arguments = [action, address]
    try helper.run()
    helper.waitUntilExit()
    if helper.terminationStatus != 0 {
        throw RoutingEvidenceMissing(description: "the Bluetooth helper completed \(action)")
    }
}

private final class MixerToneDetector {
    let first = Atomic(0.0)
    let second = Atomic(0.0)
    let outputFirst = Atomic(0.0)
    let outputSecond = Atomic(0.0)
    let renderDifference = Atomic(0.0)
    let firstPeak = Atomic(0.0)
    let watchFirstPeak = Atomic(false)
    let effectChanged = Atomic(false)
    private var input: Meter
    private var output: Meter
    private let chain: RenderChain

    init(_ firstFrequency: Double, _ secondFrequency: Double, sampleRate: Double, chain: RenderChain, window: Int = 2_048) {
        let first = Tone(coefficient: 2 * cos(2 * .pi * firstFrequency / sampleRate))
        let second = Tone(coefficient: 2 * cos(2 * .pi * secondFrequency / sampleRate))
        input = Meter(first: first, second: second, window: window)
        output = Meter(first: first, second: second, window: window)
        self.chain = chain
    }

    func render(_ time: UnsafePointer<AudioTimeStamp>, _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>,
                _ outLeft: UnsafeMutablePointer<Float>, _ outRight: UnsafeMutablePointer<Float>, _ frames: UInt32) {
        renderCaptured(time, nil, left, right, outLeft, outRight, frames)
    }

    func renderCaptured(_ time: UnsafePointer<AudioTimeStamp>, _ channels: UnsafeBufferPointer<UnsafePointer<Float>?>?,
                        _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ outLeft: UnsafeMutablePointer<Float>,
                        _ outRight: UnsafeMutablePointer<Float>, _ frames: UInt32) {
        let length = Int(frames)
        if let levels = input.measure(left, length: length) {
            first.store(levels.0, ordering: .relaxed)
            second.store(levels.1, ordering: .relaxed)
            if watchFirstPeak.load(ordering: .relaxed), levels.0 > firstPeak.load(ordering: .relaxed) {
                firstPeak.store(levels.0, ordering: .relaxed)
            }
        }
        chain.renderCaptured(time, channels, left, right, outLeft, outRight, frames)
        if let levels = output.measure(UnsafePointer(outLeft), length: length) {
            outputFirst.store(levels.0, ordering: .relaxed)
            outputSecond.store(levels.1, ordering: .relaxed)
        }
        var difference = 0.0
        for index in 0..<length { difference = max(difference, Double(abs(left[index] - outLeft[index]))) }
        renderDifference.store(difference, ordering: .relaxed)
        if difference > 0.001, !effectChanged.load(ordering: .relaxed) {
            effectChanged.store(true, ordering: .relaxed)
        }
    }

    private struct Meter {
        var first: Tone
        var second: Tone
        let window: Int
        private var position = 0

        init(first: Tone, second: Tone, window: Int) {
            self.first = first
            self.second = second
            self.window = window
        }

        mutating func measure(_ samples: UnsafePointer<Float>, length: Int) -> (Double, Double)? {
            var levels: (Double, Double)?
            for index in 0..<length {
                let sample = Double(samples[index])
                first.add(sample)
                second.add(sample)
                position += 1
                if position == window {
                    levels = (first.finish(window), second.finish(window))
                    position = 0
                }
            }
            return levels
        }
    }

    private struct Tone {
        let coefficient: Double
        var previous = 0.0
        var beforePrevious = 0.0

        mutating func add(_ sample: Double) {
            let current = sample + coefficient * previous - beforePrevious
            beforePrevious = previous
            previous = current
        }

        mutating func finish(_ frames: Int) -> Double {
            let energy = previous * previous + beforePrevious * beforePrevious - coefficient * previous * beforePrevious
            previous = 0
            beforePrevious = 0
            return 2 * sqrt(max(0, energy)) / Double(frames)
        }
    }
}

private final class LiveRouteDetector {
    let captured = Atomic(false)
    let changed = Atomic(false)
    private let chain: RenderChain?

    init(chain: RenderChain?) { self.chain = chain }

    func render(
        _ time: UnsafePointer<AudioTimeStamp>, _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>,
        _ outputLeft: UnsafeMutablePointer<Float>, _ outputRight: UnsafeMutablePointer<Float>, _ frames: UInt32
    ) {
        chain?.render(time, left, right, outputLeft, outputRight, frames)
        var heardInput = false
        var heardChange = false
        for index in 0..<Int(frames) {
            heardInput = heardInput || abs(left[index]) > 0.00001 || abs(right[index]) > 0.00001
            if chain != nil {
                heardChange = heardChange || abs(outputLeft[index] - left[index]) > 0.00001
            }
        }
        if heardInput { captured.store(true, ordering: .relaxed) }
        if heardChange { changed.store(true, ordering: .relaxed) }
    }
}
