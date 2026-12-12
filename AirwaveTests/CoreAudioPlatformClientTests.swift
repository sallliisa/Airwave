import CoreAudio
import XCTest
@testable import Airwave

final class CoreAudioPlatformClientTests: XCTestCase {
    func testPermissionFailuresAreNotRetryableRenderErrors() {
        for code in [kAudioHardwareIllegalOperationError, kAudioDevicePermissionsError] {
            XCTAssertEqual(CoreAudioErrorMapping.ioStart(code), .permissionDenied)
        }
        XCTAssertEqual(AudioCaptureVerificationPolicy.event(forRenderStatus: kAudioDevicePermissionsError), .permissionDenied)
        XCTAssertEqual(AudioCaptureVerificationPolicy.event(forRenderStatus: -50), .renderFailed(-50))
    }

    func testSignalRequiresSustainedFiniteAudioAcrossCallbackBoundaries() {
        let threshold = CaptureSignalPolicy.sampleThreshold
        for (level, expected) in [(threshold, true), (-threshold, true), (threshold.nextDown, false),
                                  (.nan, false), (.infinity, false), (0, false)] {
            var policy = CaptureSignalPolicy()
            let samples = [Float](repeating: level, count: 2_048)
            XCTAssertFalse(policy.observe(channel: samples, frameCount: 2_047))
            XCTAssertEqual(policy.observe(channel: samples, frameCount: 1), expected)
        }
        for count in [1, 1_023, 1_024] {
            var policy = CaptureSignalPolicy()
            let samples = [Float](repeating: 1, count: count) + [Float](repeating: 0, count: 2_048 - count)
            XCTAssertEqual(policy.observe(channel: samples, frameCount: samples.count), count == 1_024)
        }
    }

    func testVerificationCountsEachChannelSeparatelyAndStillReportsRenderFailure() {
        var state = CoreAudioIOVerificationState(inputChannelCount: 8)
        let signal = [Float](repeating: 0.1, count: 2_048)
        signal.withUnsafeBufferPointer { samples in
            func observe(_ channel: Int, frames: Int) -> AudioCaptureVerificationEvent? {
                var inputs = [UnsafePointer<Float>?](repeating: nil, count: 8)
                inputs[channel] = samples.baseAddress
                return state.observeSignal(inputChannels: inputs, inputChannelCount: inputs.count, frameCount: frames)
            }
            for channel in [7, 1, 2, 3] { XCTAssertNil(observe(channel, frames: 512)) }
            XCTAssertNil(observe(7, frames: 1_536))
            XCTAssertEqual(observe(7, frames: 512), .signalDetected)
            XCTAssertNil(observe(7, frames: 2_048))
        }
        XCTAssertEqual(state.observeRenderFailure(status: -50), .renderFailed(-50))
        XCTAssertNil(state.observeRenderFailure(status: -51))
    }

    func testCallbackSilencesStaleSamplesEvenForInvalidLayoutsAndPreservesCanaries() {
        for width in [2, 4] {
            let buffers = AudioBufferList.allocate(maximumBuffers: width)
            defer { buffers.unsafeMutablePointer.deallocate() }
            var samples = [Float](repeating: 5, count: 33 * width)
            samples.withUnsafeMutableBufferPointer { data in
                for i in 0..<width {
                    buffers[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 33 * 4, mData: data.baseAddress! + 33 * i)
                }
                let prepared = StereoCallbackBridge.prepare(ioData: buffers.unsafeMutablePointer, requestedFrames: 32)
                XCTAssertEqual(prepared.output?.frameCount, width == 2 ? 32 : nil)
            }
            for i in 0..<width {
                XCTAssertEqual(Array(samples[i * 33..<(i + 1) * 33]), Array(repeating: 0, count: 32) + [5])
            }
        }
    }

    func testChannelMapsSkipMicrophoneInputsAndRespectReversedNonAdjacentDestinations() throws {
        let output = profileDevice(id: 7, uid: "usb", name: "USB", channels: 4, channelLabels: [1, 2, 1, 2])
        guard case .resolved(let route) = OutputRoutingResolver.resolve(output: output, channels: .init(left: 4, right: 2))
        else { return XCTFail("Duplicate stereo labels must support routing") }

        let maps = try AUHALChannelMapBuilder.make(
            routing: route, physicalInputStreamChannelCounts: [2, 1], aggregateInputStreamChannelCounts: [2, 1, 4])
        XCTAssertEqual(maps.input, [3, 4])
        XCTAssertEqual(maps.output, [-1, 1, -1, 0])
        for counts in [[2, 1, 3], [2, 2, 4]] {
            XCTAssertThrowsError(try AUHALChannelMapBuilder.make(
                routing: route, physicalInputStreamChannelCounts: [2, 1], aggregateInputStreamChannelCounts: counts))
        }
    }

    func testMultiStreamTapUsesPreferredSourceIndependentOfDestination() throws {
        let output = profileDevice(
            id: 7, uid: "usb", name: "USB", channels: 4, streamCount: 2,
            streams: [.init(streamIndex: 0, startingChannel: 1, channelCount: 2),
                      .init(streamIndex: 1, startingChannel: 3, channelCount: 2)],
            preferredStereoChannels: .init(left: 3, right: 4))
        let platform = RecordingAudioPlatformClient(device: output)
        let pipeline = platform.pipeline()
        guard case .resolved(let route) = OutputRoutingResolver.resolve(output: output, channels: .init(left: 4, right: 1))
        else { return XCTFail("Destination may span streams") }
        try pipeline.start(on: route, purpose: .processing, verificationHandler: { _ in })
        let request = try XCTUnwrap(platform.tapRequests.first)
        XCTAssertEqual(request.streamIndex, 1)
        XCTAssertEqual(request.channelCount, 2)
        XCTAssertEqual(platform.routings.first?.sourceChannelIndices, [0, 1])
        XCTAssertEqual(platform.routings.first?.outputChannels, .init(left: 4, right: 1))
        try pipeline.stop()
    }

    func testSurroundCaptureKeepsEverySourceChannel() {
        for width in [6, 8, 12] {
            let output = profileDevice(id: 1, uid: "a", name: "Surround", channels: width)
            guard case .resolved(let route) = OutputRoutingResolver.resolve(output: output) else {
                return XCTFail("Missing surround route for \(width) channels")
            }
            XCTAssertEqual(route.sourceChannelIndices, Array(0..<width))
            XCTAssertEqual(route.inputLayout.channels.count, width)
        }
    }

    func testUnsafeRoutesFailBeforeOpeningATap() {
        let outputs = [
            profileDevice(id: 1, uid: "a", name: "Virtual", virtual: true),
            profileDevice(id: 1, uid: "b", name: "Aggregate", aggregate: true),
            profileDevice(id: 1, uid: "c", name: "Mono", channels: 1),
            profileDevice(id: 1, uid: "d", name: "Invalid Rate", rate: .nan),
            profileDevice(id: 1, uid: "e", name: "Missing stream metadata", channels: 4, streamCount: 2, streams: [])
        ]
        for output in outputs {
            if case .resolved = OutputRoutingResolver.resolve(output: output) { XCTFail(output.name) }
        }
    }

    func testFailedListenerBindingRemovesPartialRegistrations() {
        var active = Set<AudioObjectPropertySelector>()
        let listeners = CurrentDeviceListenerSet(add: { _, address in
            if address.mSelector == kAudioDevicePropertyStreamConfiguration { return -50 }
            active.insert(address.mSelector)
            return noErr
        }, remove: { _, address in
            active.remove(address.mSelector)
            return noErr
        }, read: { _ in throw AudioRuntimeError.deviceLost })
        XCTAssertThrowsError(try listeners.bind(deviceID: 6))
        XCTAssertTrue(active.isEmpty)
    }

    func testDescriptorRetriesCoalesceRecoverOrReportLossAndIgnoreStaleDevice() throws {
        enum Outcome: CaseIterable { case recover, lost, replaced }
        for outcome in Outcome.allCases {
            let device = profileDevice(id: 1, uid: "usb", name: "USB")
            var reads = 0
            var delivered: [OutputDeviceDescriptor?] = []
            var work: [DispatchWorkItem] = []
            let listeners = CurrentDeviceListenerSet(
                add: { _, _ in noErr }, remove: { _, _ in noErr },
                read: { _ in
                    reads += 1
                    if outcome == .recover, reads == 5 { return device }
                    throw AudioRuntimeError.deviceLost
                }, schedule: { _, item in work.append(item) })
            try listeners.bind(deviceID: 1)
            for _ in 0..<3 { listeners.refresh { delivered.append($0) } }
            XCTAssertEqual(work.count, 1)
            if outcome == .replaced { try listeners.bind(deviceID: 2) }
            for _ in 0..<8 where !work.isEmpty { work.removeFirst().perform() }
            XCTAssertTrue(work.isEmpty, "Retries must be bounded")
            switch outcome {
            case .replaced: XCTAssertTrue(delivered.isEmpty)
            case .lost: XCTAssertEqual(delivered, [nil])
            case .recover: XCTAssertEqual(delivered, [device])
            }
        }
    }
}
