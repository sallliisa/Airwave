import AudioToolbox
import AVFoundation
import CoreAudio
import Synchronization
@testable import Airwave3
import XCTest

func plist(_ value: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
}

func readPlist(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
}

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

    @MainActor
    func testLegacyProfileKeepsEffectOrderAndMovesSpatialBypassToHost() throws {
        let location = try scratchDirectory().appending(path: "legacy.plist")
        let store = ProfileStore(url: location)
        let component = EffectComponent(id: .airwaveSpatial, name: "Spatial", manufacturer: "Airwave")
        let second = EffectSlot(component)
        var slot = EffectSlot(component)
        slot.state = try plist(["AirwaveSpatial.bypass": true, "AirwaveSpatial.bundledPreset": "room"])
        try PropertyListEncoder().encode(["headphones": [slot, second]]).write(to: location)

        let host = HostController(store: store, defaults: try isolatedDefaults(), currentOutput: { throw CocoaError(.fileNoSuchFile) },
                                  availableOutputs: { [] })
        defer { host.shutdown() }
        XCTAssertEqual(host.effectSlot(slot.id, for: "headphones")?.isBypassed, true)
        host.setBypass(slot.id, false, for: "headphones")

        let slots = try XCTUnwrap(store.load()["headphones"]?.slots)
        XCTAssertEqual(slots.map(\.id), [slot.id, second.id])
        let saved = try XCTUnwrap(slots.first)
        let document = try readPlist(XCTUnwrap(saved.state))
        XCTAssertFalse(saved.isBypassed)
        XCTAssertEqual(document["AirwaveSpatial.bypass"] as? Bool, false)
        XCTAssertEqual(document["AirwaveSpatial.bundledPreset"] as? String, "room")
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
        let secondSlot = EffectSlot(example)
        try store.save([second.uid: DeviceProfile(name: second.name, slots: [secondSlot])])
        var output = first
        let host = HostController(store: store, defaults: try isolatedDefaults(), currentOutput: { output }, availableOutputs: { [first] })
        defer { host.shutdown() }

        host.selectEditingDevice(second.uid)
        XCTAssertEqual(host.outputDevices.first(where: { $0.id == second.uid })?.isConnected, false)
        XCTAssertEqual(host.editingSlots, [secondSlot])
        host.setEditingBypass(secondSlot.id, true)
        host.selectCurrentOutputForEditing()
        XCTAssertTrue(host.editingSlots.isEmpty)

        output = second
        for _ in 0..<25 where host.outputName != second.name {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(host.outputName, second.name)
        XCTAssertEqual(host.editingSlots.first?.id, secondSlot.id)
        XCTAssertEqual(host.editingSlots.first?.isBypassed, true)
        XCTAssertNotNil(host.editingSlotIssues[secondSlot.id])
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
            let channels = (0...1).map { BufferChannel(buffer: $0, offset: 0, stride: 1) }
            let tap = TapInput(channels: channels, gain: source.gain)
            var output: [Float] = [0, 0]
            let input = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            XCTAssertTrue(tap.mix(from: input, into: &output, channelStride: 1, frames: 1, gainStep: 1), line: line)
            XCTAssertEqual(output, [0.25, -0.25], line: line)
        }
        try check(["speakers", pin.uid], system: "speakers", separate: true)
        try check(["speakers"], system: "speakers", separate: false)
        try check(["speakers", pin.uid], system: pin.uid, separate: false)
        try check(["speakers", pin.uid], system: "speakers", separate: true)
    }

    func testGainRampFinishesBetweenSamplesOfAnOddSizedBlock() throws {
        let frames = 7
        let gain = AppMixerGain(0)
        for stride in [1, 2] {
            gain.set(0)
            let left = BufferChannel(buffer: 0, offset: 0, stride: stride)
            let right = BufferChannel(buffer: stride == 1 ? 1 : 0, offset: stride - 1, stride: stride)
            let tap = TapInput(channels: [left, right], gain: gain)
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                    channels: 2, interleaved: stride == 2))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = buffer.frameCapacity
            let data = try XCTUnwrap(buffer.floatChannelData)
            for frame in 0..<frames {
                data[0][frame * stride] = 1
                data[1][frame * stride] = -2
            }
            let blocks: [(target: Float, levels: [Float])] = [
                (1, [0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875]),
                (1, [1, 1, 1, 1, 1, 1, 1]),
                (0.5, [0.875, 0.75, 0.625, 0.5, 0.5, 0.5, 0.5])
            ]
            for (target, expected) in blocks {
                gain.set(target)
                var output = [Float](repeating: 0.5, count: 2 * frames)
                let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                XCTAssertTrue(tap.mix(from: list, into: &output, channelStride: frames, frames: frames, gainStep: 0.125))
                XCTAssertEqual(output, expected.map { 0.5 + $0 } + expected.map { 0.5 - 2 * $0 })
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
    func testLiveMixerSeparatesTwoSourcesBeforeAirwave() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SYSTEM_AUDIO_HOST_LIVE"] == "1",
            "Set TEST_RUNNER_SYSTEM_AUDIO_HOST_LIVE=1 for the live mixer test.")
        let output = try SystemAudioRoute.currentOutput()
        let scratch = try scratchDirectory()
        let firstTone = 1_125.0
        let secondTone = 3_000.0
        let firstFile = try tone(firstTone, in: scratch)
        let secondFile = try tone(secondTone, in: scratch)
        let fixtureBundleID = "com.southneuhof.SystemAudioHost.LiveTone"
        let executable = try toneApplication(in: scratch, bundleID: fixtureBundleID)
        let first = try play(firstFile, executable: executable)
        defer { stop(first) }
        let second = try play(secondFile)
        defer { stop(second) }

        let component = try XCTUnwrap(EffectCatalog.discover().first { $0.id == .airwaveSpatial })
        let effect = try await LiveEffect.load(
            EffectSlot(component), sampleRate: output.sampleRate, maximumFrames: SystemAudioRoute.maximumFrames
        )
        let chain = RenderChain()
        chain.replace(with: [effect])
        let detector = MixerToneDetector(firstTone, secondTone, sampleRate: output.sampleRate, chain: chain)
        let mixer = AppMixer(defaults: try isolatedDefaults())
        let catalog = AudioApplicationCatalog()
        for _ in 0..<50 {
            let apps = catalog.scan(output: output) ?? []
            if let app = apps.first(where: { $0.id == fixtureBundleID && $0.hasActiveOutput }) {
                mixer.update([app])
                break
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        _ = try XCTUnwrap(mixer.rows.first { $0.id == fixtureBundleID })

        let route = try SystemAudioRoute(.init(output: output, sources: mixer.sources), render: detector.render)
        try route.start()
        defer { route.stop() }
        let initial = try await waitForTones(detector, phase: "both apps at full gain") { $0 > 0.0045 && $1 > 0.0045 }
        mixer.setVolume(25, for: fixtureBundleID)
        _ = try await waitForTones(detector, phase: "25% of \(initial.0)") {
            abs($0 / initial.0 - 0.25) < 0.09 && abs($1 / initial.1 - 1) < 0.22
        }
        mixer.setMuted(true, for: fixtureBundleID)
        _ = try await waitForTones(detector, phase: "mute") { $0 < initial.0 * 0.1 && abs($1 / initial.1 - 1) < 0.22 }
        mixer.setVolume(100, for: fixtureBundleID)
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

    private func tone(_ frequency: Double, in directory: URL) throws -> URL {
        let url = directory.appending(path: "\(frequency).wav")
        let rate = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<Int(buffer.frameLength) { channel[i] = 0.008 * Float(sin(2 * .pi * frequency * Double(i) / rate)) }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for _ in 0..<24 { try file.write(from: buffer) }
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
}

private final class MixerToneDetector {
    let first = Atomic(0.0)
    let second = Atomic(0.0)
    let effectChanged = Atomic(false)
    private var firstTone: Tone
    private var secondTone: Tone
    private var position = 0
    private let chain: RenderChain

    init(_ firstFrequency: Double, _ secondFrequency: Double, sampleRate: Double, chain: RenderChain) {
        firstTone = Tone(coefficient: 2 * cos(2 * .pi * firstFrequency / sampleRate))
        secondTone = Tone(coefficient: 2 * cos(2 * .pi * secondFrequency / sampleRate))
        self.chain = chain
    }

    func render(_ time: UnsafePointer<AudioTimeStamp>, _ planes: UnsafeBufferPointer<UnsafePointer<Float>?>?,
                _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>,
                _ outLeft: UnsafeMutablePointer<Float>, _ outRight: UnsafeMutablePointer<Float>, _ frames: UInt32) {
        chain.render(time, planes, left, right, outLeft, outRight, frames)
        let window = 2_048
        var changed = false
        for index in 0..<Int(frames) {
            changed = changed || abs(left[index] - outLeft[index]) > 0.001
            firstTone.add(Double(left[index]))
            secondTone.add(Double(left[index]))
            position += 1
            guard position == window else { continue }
            position = 0
            first.store(firstTone.finish(window), ordering: .relaxed)
            second.store(secondTone.finish(window), ordering: .relaxed)
        }
        if changed { effectChanged.store(true, ordering: .relaxed) }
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
