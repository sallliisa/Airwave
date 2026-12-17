import AVFoundation
import XCTest
@testable import Airwave3

class HostTestCase: XCTestCase {
    private let domain = UUID().uuidString
    lazy var defaults = UserDefaults(suiteName: domain)!
    lazy var root = FileManager.default.temporaryDirectory.appending(path: domain)
    lazy var profiles = ProfileStore(url: root.appending(path: "profiles.plist"))

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defaults.set(false, forKey: "ProcessingEnabled")
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: domain)
        try FileManager.default.removeItem(at: root)
    }
}

@MainActor final class RoutingTests: HostTestCase {
    private let spatial = EffectComponent(id: .airwaveSpatial, name: "Spatial", manufacturer: "Airwave")
    private let speakers = OutputDevice(id: 1, uid: "speakers", name: "Speakers", sampleRate: 48_000)

    func testFixtureCannotStartLiveCaptureEvenWithOptIn() {
        let fixture = ["SYSTEM_AUDIO_HOST_TEST_PROFILE": "test", "SYSTEM_AUDIO_HOST_LIVE": "1"]
        XCTAssertFalse(AudioCapturePolicy(environment: fixture).allowsProcessTaps)
    }

    func testOfflineChainRenegotiatesSurroundOnReconnectAndReorder() async throws {
        let routing = OutputDeviceDescriptor(uid: "six", channelLabels: nil, outputChannelCount: 6, nominalSampleRate: 48_000,
            isVirtual: false, isAggregate: false, outputStreamCount: 1,
            outputStreams: [.init(streamIndex: 0, startingChannel: 1, channelCount: 6)], preferredStereoChannels: .init(left: 1, right: 2))
        let eq = EffectComponent(id: .airwaveEqualizer, name: "Equalizer", manufacturer: "Airwave")
        var broken = EffectSlot(eq), room = EffectSlot(spatial)
        broken.state = Data([0])
        room.state = try PlistFile.encode(["AirwaveSpatial.bypass": true, "AirwaveSpatial.bundledPreset": "room"])
        let filter = EffectSlot(eq)
        try profiles.save([routing.uid: .init(name: "Interface", slots: [broken, filter, room])])
        var output = speakers
        weak var spatialUnit: AUAudioUnit?
        let catalog = EffectCatalog(list: { [spatial] in [spatial, eq] }, instantiate: { id in
            let unit = try await EffectCatalog.systemInstantiate(id)
            if id == .airwaveSpatial { spatialUnit = unit }
            return unit
        })
        let host = HostController(store: profiles, defaults: defaults, currentOutput: { output },
                                  availableOutputs: { [output] }, effectCatalog: catalog)
        defer { host.shutdown() }
        host.selectEditingDevice(routing.uid)
        XCTAssertEqual(host.editingSlots.map(\.isBypassed), [false, false, true])
        host.setEditingBypass(room.id, false)
        host.setEditingBypass(filter.id, true)
        host.selectCurrentOutputForEditing()
        host.suspendForSleep()
        output = OutputDevice(id: 2, uid: routing.uid, name: "Interface", sampleRate: 48_000, routing: routing)
        host.resumeAfterWake()
        func waitForSpatialWidth(_ expected: AVAudioChannelCount, line: UInt = #line) async throws {
            for _ in 0..<100 {
                if host.editingSlotIssues[broken.id] != nil, let unit = spatialUnit, unit.renderResourcesAllocated,
                   unit.inputBusses[0].format.channelCount == expected { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Expected Spatial to receive \(expected) channels. Issues \(host.editingSlotIssues)", line: line)
        }
        try await waitForSpatialWidth(6)
        host.setEditingBypass(filter.id, false)
        try await waitForSpatialWidth(2)
        host.moveEditing(from: [2], to: 0)
        try await waitForSpatialWidth(6)
        let pair = StereoOutputChannels(left: 4, right: 2)
        try host.configureOutput(for: output.uid, channels: pair)
        host.resetEffects(for: output.uid)
        let saved = try XCTUnwrap(profiles.load()[output.uid])
        XCTAssertTrue(saved.slots.isEmpty)
        XCTAssertEqual(saved.outputChannels, pair)
    }

    func testHeadroomOnlyLimitsProcessedAudio() async throws {
        let effect = try await LiveEffect(EffectSlot(spatial), sampleRate: 48_000, maximumFrames: 1024)
        let chain = RenderChain()
        chain.replace(with: [effect])
        let signal = (0..<1024).map { sin(Float($0) * 0.32) * 10 }
        var left = [Float](repeating: 0, count: signal.count), right = left
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        for bypass in [true, false, true] {
            effect.unit.shouldBypassEffect = bypass
            for _ in 0..<4 {
                chain.render(&time, nil, signal, signal, &left, &right, 1024)
                time.mSampleTime += 1024
            }
            if bypass { XCTAssertEqual([left, right], [signal, signal]) }
            else {
                let peak = try XCTUnwrap((left + right).map(abs).max())
                XCTAssertTrue((0.9...0.98).contains(peak), "Processed peak \(peak)")
            }
        }
    }

    private func plane(_ index: Int) -> BufferChannel { .init(buffer: index, offset: 0, stride: 1) }

    private func pcm(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(samples.count)))
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        buffer.frameLength = 1
        for (i, value) in samples.enumerated() { buffer.floatChannelData![i][0] = value }
        return buffer
    }

    func testOnlyPinnedMusicIsAttenuatedAcrossFallbackAndReconnect() throws {
        let mixer = AppMixer(defaults: defaults), pin = AppMixerOutput(uid: "phones", name: "Headphones")
        mixer.update([.init(id: "music", name: "Music", icon: nil, bundleID: nil, processIDs: [1], hasActiveOutput: true),
                      .init(id: "call", name: "Call", icon: nil, bundleID: nil, processIDs: [2], hasActiveOutput: true)])
        mixer.setVolume(25, for: "music")
        mixer.setOutput(pin, for: "music")
        let buffer = try pcm([1, -1])
        func levels(_ sources: [AppMixerSource]) -> [AudioObjectID: Float] {
            var result: [AudioObjectID: Float] = [:]
            for source in sources where !source.processIDs.isEmpty {
                var samples: [Float] = [0, 0]
                let tap = TapInput(channels: [plane(0), plane(1)], gain: source.gain)
                let input = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                XCTAssertTrue(tap.mix(from: input, into: &samples, channelStride: 1, frames: 1, gainStep: 1))
                for id in source.processIDs { result[id, default: 0] += samples[0] }
            }
            return result
        }
        let phones = OutputDevice(id: 2, uid: pin.uid, name: pin.name, sampleRate: 48_000)
        for connected in [true, false, true] {
            let plan = mixer.routing(to: speakers) { _ in connected ? phones : nil }
            XCTAssertEqual(plan.adjustedProcessIDs, [1])
            XCTAssertEqual(levels(plan.system.sources), connected ? [2: 1] : [1: 0.25, 2: 1])
            XCTAssertEqual(levels(plan.pinned[pin.uid]?.sources ?? []), connected ? [1: 0.25] : [:])
        }
        mixer.setMuted(true, for: "music")
        XCTAssertEqual(levels(mixer.routing(to: speakers) { _ in nil }.system.sources), [1: 0, 2: 1])
        XCTAssertEqual(AppMixer(defaults: defaults).rows.first?.output, pin)
    }

    func testSurroundMixRoutesRearsToSelectedOutputPair() throws {
        let input = try pcm([1, 2, 3, 4, 5, 6]), output = try pcm([99, 99, 99, 99])
        let main = TapInput(channels: (0..<6).map(plane), gain: nil)
        let app = TapInput(channels: [plane(0), plane(1)], gain: AppMixerGain(0.25))
        let route = StereoIOBridge(tapInputs: [main, app], sampleRate: 48_000, outputLeft: plane(3), outputRight: plane(0),
                                   inputLayout: .surround51, clearsUnusedOutputs: true) {
            _, planes, _, _, left, right, _ in
            guard let planes, planes.count == 6 else { return XCTFail("Lost surround channels") }
            XCTAssertEqual(planes[0]?[0], 1.25)
            XCTAssertEqual(planes[1]?[0], 2.5)
            left.pointee = planes[4]!.pointee
            right.pointee = planes[5]!.pointee
        }
        route.enabled.store(true, ordering: .releasing)
        var time = AudioTimeStamp()
        route.process(input: input.audioBufferList, output: output.mutableAudioBufferList, timestamp: &time)
        XCTAssertEqual((0..<4).map { output.floatChannelData![$0][0] }, [6, 0, 0, 5])
    }

    func testLateAudioUnitRegistrationClearsUnavailableIssue() async throws {
        let eq = EffectComponent.equalizer
        let slot = EffectSlot(eq)
        try profiles.save(["offline": .init(name: "Test Headphones", slots: [slot])])
        var registered: [EffectComponent] = []
        let catalog = EffectCatalog(list: { registered })
        let host = HostController(store: profiles, defaults: defaults, currentOutput: { self.speakers },
                                  availableOutputs: { [self.speakers] }, effectCatalog: catalog)
        defer { host.shutdown() }
        host.selectEditingDevice("offline")
        XCTAssertNotNil(host.editingSlotIssues[slot.id])

        registered = [eq]
        NotificationCenter.default.post(name: AVAudioUnitComponentManager.registrationsChangedNotification,
                                        object: AVAudioUnitComponentManager.shared())
        for _ in 0..<50 {
            if host.editingSlotIssues[slot.id] == nil && host.components == [eq] { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Expected late Audio Unit registration to clear slot issues: \(host.editingSlotIssues)")
    }
}
