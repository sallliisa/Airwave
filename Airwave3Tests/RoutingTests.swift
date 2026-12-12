import AudioToolbox
import AVFoundation
import CoreAudio
import Synchronization
import XCTest
@testable import Airwave3

final class RoutingTests: XCTestCase {
    private func interface(streams: Int, width: Int, labels: [UInt32]? = nil) -> OutputDevice {
        let routing = OutputDeviceDescriptor(
            uid: "interface", channelLabels: labels, outputChannelCount: streams * width, nominalSampleRate: 48_000,
            isVirtual: false, isAggregate: false, outputStreamCount: streams,
            outputStreams: (0..<streams).map { .init(streamIndex: $0, startingChannel: 1 + $0 * width, channelCount: width) },
            preferredStereoChannels: .init(left: 1, right: 2))
        return OutputDevice(id: 1, uid: routing.uid, name: "Interface", sampleRate: routing.nominalSampleRate, routing: routing)
    }

    @MainActor
    func testSurroundFollowsTheFirstRunnableEffect() async throws {
        let store = try scratchProfiles()
        let defaults = try isolatedDefaults(processing: false)
        let output = interface(streams: 1, width: 6)
        XCTAssertEqual(output.captureLayout, InputLayout.surround51)
        let spatialComponent = EffectComponent(id: .airwaveSpatial, name: "Spatial", manufacturer: "Airwave")
        let spatial = EffectSlot(spatialComponent)
        let lowPass = ComponentID(AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_LowPassFilter,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
        ))
        let apple = EffectComponent(id: lowPass, name: "Lowpass", manufacturer: "Apple")
        var failed = EffectSlot(apple)
        failed.state = Data([0])
        var bypassed = EffectSlot(apple)
        bypassed.isBypassed = true
        try store.save([output.uid: DeviceProfile(
            name: output.name, sampleRate: output.sampleRate, slots: [failed, bypassed, spatial]
        )])

        weak var spatialUnit: AUAudioUnit?
        let catalog = EffectCatalog(list: { [spatialComponent, apple] }, instantiate: { id in
            let unit = try await EffectCatalog.systemInstantiate(id)
            if id == .airwaveSpatial { spatialUnit = unit }
            return unit
        })
        let host = HostController(store: store, defaults: defaults, currentOutput: { output },
                                  availableOutputs: { [output] }, effectCatalog: catalog)
        defer { host.shutdown() }

        func waitForSpatialWidth(_ expected: AVAudioChannelCount, line: UInt = #line) async throws {
            for _ in 0..<100 {
                if let unit = spatialUnit, unit.renderResourcesAllocated,
                   unit.inputBusses[0].format.channelCount == expected, host.editingSlotIssues[failed.id] != nil { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Expected Spatial to receive \(expected) channels. Issues \(host.editingSlotIssues)", line: line)
        }

        try await waitForSpatialWidth(6)
        host.setEditingBypass(bypassed.id, false)
        try await waitForSpatialWidth(2)
        host.moveEditing(from: IndexSet(integer: 2), to: 0)
        try await waitForSpatialWidth(6)
        XCTAssertNil(host.editingSlotIssues[spatial.id])
    }

    @MainActor
    func testNativeSpatialBypassPreservesDrySamplesAndUnbypassRestoresHeadroom() async throws {
        let component = try XCTUnwrap(EffectCatalog.discover().first { $0.id == .airwaveSpatial })
        var slot = EffectSlot(component)
        slot.state = try plist(["AirwaveSpatial.bypass": true])
        let frames = 1_024
        let spatial = try await LiveEffect.load(slot, sampleRate: 48_000, maximumFrames: UInt32(frames))
        let chain = RenderChain()
        chain.replace(with: [spatial])

        var dryLeft = (0..<frames).map { sin(Float($0) * 0.32) * 10 }
        dryLeft[0] = -0.0
        let inputRight = Array(dryLeft.reversed())
        var left = [Float](repeating: 0, count: frames)
        var right = left
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        func render() {
            chain.render(&time, nil, dryLeft, inputRight, &left, &right, UInt32(frames))
            time.mSampleTime += Double(frames)
        }
        func assertDry() {
            XCTAssertEqual(left.map(\.bitPattern), dryLeft.map(\.bitPattern))
            XCTAssertEqual(right.map(\.bitPattern), inputRight.map(\.bitPattern))
        }

        render()
        assertDry()

        spatial.unit.shouldBypassEffect = false
        for _ in 0..<4 { render() }
        let peak = max(left.map(abs).max() ?? 0, right.map(abs).max() ?? 0)
        XCTAssertGreaterThan(peak, 0.9)
        XCTAssertLessThanOrEqual(peak, 0.98)

        spatial.unit.shouldBypassEffect = true
        for _ in 0..<4 { render() }
        assertDry()
        XCTAssertEqual(spatial.stage.failure.load(ordering: .relaxed), noErr)
    }

    func testSurroundMixPreservesOriginalChannelsAndRoutesToSelectedOutputPair() {
        let frames = 3
        let mainSamples = (0..<(6 * frames)).map { Float($0) }
        let appSamples = (0..<(6 * frames)).map { _ in Float(4) }
        var firstOutput = [Float](repeating: 99, count: 2 * frames)
        var secondOutput = firstOutput
        let nativeInputs = AudioBufferList.allocate(maximumBuffers: 2)
        let nativeOutputs = AudioBufferList.allocate(maximumBuffers: 2)
        nativeInputs.count = 2
        nativeOutputs.count = 2
        defer {
            nativeInputs.unsafeMutablePointer.deallocate()
            nativeOutputs.unsafeMutablePointer.deallocate()
        }

        let layout = InputLayout.surround51
        let appGain = AppMixerGain(0.25)
        let mainInput = (0..<6).map { BufferChannel(buffer: 0, offset: $0, stride: 6) }
        let appInput = (0..<6).map { BufferChannel(buffer: 1, offset: $0, stride: 6) }
        let route = StereoIOBridge(
            tapInputs: [
                TapInput(channels: mainInput, gain: nil),
                TapInput(channels: appInput, gain: appGain),
                TapInput(channels: Array(mainInput.prefix(2)), gain: appGain)
            ],
            sampleRate: 48_000,
            outputLeft: BufferChannel(buffer: 1, offset: 1, stride: 2),
            outputRight: BufferChannel(buffer: 0, offset: 0, stride: 2),
            verification: false,
            inputLayout: layout, clearsUnusedOutputs: true,
            render: { _, planes, _, _, left, right, frames in
                XCTAssertEqual(planes?.count, 6)
                guard let planes, let backLeft = planes[4], let backRight = planes[5] else { return }
                XCTAssertEqual(planes[0]?[1], 8.5)
                XCTAssertEqual(planes[1]?[1], 9.75)
                left.update(from: backLeft, count: Int(frames))
                right.update(from: backRight, count: Int(frames))
            }
        )
        route.enabled.store(true, ordering: .releasing)

        mainSamples.withUnsafeBufferPointer { main in
            appSamples.withUnsafeBufferPointer { app in
                firstOutput.withUnsafeMutableBufferPointer { first in
                    secondOutput.withUnsafeMutableBufferPointer { second in
                        nativeInputs[0] = buffer(main, channelCount: 6)
                        nativeInputs[1] = buffer(app, channelCount: 6)
                        nativeOutputs[0] = buffer(UnsafeBufferPointer(first), channelCount: 2)
                        nativeOutputs[1] = buffer(UnsafeBufferPointer(second), channelCount: 2)
                        var timestamp = AudioTimeStamp()
                        route.process(
                            input: UnsafePointer(nativeInputs.unsafeMutablePointer),
                            output: nativeOutputs.unsafeMutablePointer, timestamp: &timestamp
                        )
                    }
                }
            }
        }

        XCTAssertEqual(firstOutput, [6, 0, 12, 0, 18, 0])
        XCTAssertEqual(secondOutput, [0, 5, 0, 11, 0, 17])
    }

    @MainActor
    func testSavedOutputPairSurvivesResettingTheEffectsAndCanReturnToDefault() throws {
        let store = try scratchProfiles()
        let defaults = try isolatedDefaults(processing: false)
        let output = interface(streams: 2, width: 2, labels: [1, 2, 1, 2])
        let host = HostController(store: store, defaults: defaults,
                                  currentOutput: { output }, availableOutputs: { [output] })
        defer { host.shutdown() }

        let pair = StereoOutputChannels(left: 4, right: 2)
        try host.configureOutput(for: output.uid, channels: pair)
        XCTAssertThrowsError(try host.configureOutput(
            for: output.uid, channels: StereoOutputChannels(left: 4, right: 4)
        ))
        host.addEditing(EffectComponent(id: .airwaveSpatial, name: "Spatial", manufacturer: "Airwave"))
        XCTAssertEqual(host.editingSlots.count, 1)
        host.resetEffects(for: output.uid)
        host.selectCurrentOutputForEditing()
        XCTAssertTrue(host.editingSlots.isEmpty)
        XCTAssertEqual(try store.load()[output.uid]?.outputChannels, pair)
        XCTAssertEqual(host.outputDevices.first?.outputChannels, pair)
        try host.configureOutput(for: output.uid, channels: nil)
        XCTAssertNil(try store.load()[output.uid]?.outputChannels)
        XCTAssertNil(host.outputDevices.first?.outputChannels)
    }

    private func buffer(_ samples: UnsafeBufferPointer<Float>, channelCount: UInt32) -> AudioBuffer {
        AudioBuffer(mNumberChannels: channelCount, mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
                    mData: UnsafeMutableRawPointer(mutating: samples.baseAddress))
    }
}
