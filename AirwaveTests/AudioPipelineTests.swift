import XCTest
@testable import Airwave

final class AudioPipelineTests: XCTestCase {
    func testOfflineHostCannotOpenProcessTaps() {
        XCTAssertTrue(AudioCapturePolicy.current.isTestHost)
        if ProcessInfo.processInfo.environment["SYSTEM_AUDIO_HOST_LIVE"] != "1" {
            XCTAssertFalse(AudioCapturePolicy.current.allowsProcessTaps)
        }
    }

    func testFailedStartReleasesEverythingEvenWhenTheFormatChanges() throws {
        for stage in [RecordingAudioPlatformClient.Stage.tap, .wrongRate, .aggregate, .io, .running] {
            let platform = RecordingAudioPlatformClient()
            let pipeline = platform.pipeline()
            platform.failurePoint = stage
            XCTAssertThrowsError(try platform.start(pipeline))
            XCTAssertTrue(platform.resources.isEmpty, "\(stage)")
        }
    }

    func testStopFailureRetainsDependenciesUntilRetry() throws {
        for stage in [RecordingAudioPlatformClient.Stage.running, .io, .aggregate, .tap] {
            let platform = RecordingAudioPlatformClient()
            let processor = RecordingProcessor()
            let pipeline = platform.pipeline(processor: processor)
            try platform.start(pipeline)
            platform.failurePoint = stage
            XCTAssertThrowsError(try pipeline.stop())
            XCTAssertEqual(platform.resources.last, stage)
            if stage == .running { XCTAssertEqual(processor.cleanupCount, 0) }
            try pipeline.stop()
            try pipeline.stop()
            XCTAssertTrue(platform.resources.isEmpty)
            XCTAssertEqual(processor.cleanupCount, 1)
        }
    }

    func testFadeStopsRenderingButKeepsTapUntilDeferredCleanup() throws {
        let platform = RecordingAudioPlatformClient()
        let pipeline = platform.pipeline()
        try platform.start(pipeline)
        platform.failurePoint = .tap
        let finished = expectation(description: "deferred cleanup")
        try pipeline.stop(holdingPassthroughFade: true) { error in
            XCTAssertNotNil(error)
            finished.fulfill()
        }
        XCTAssertEqual(platform.resources, [.tap, .aggregate, .io])
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(platform.resources, [.tap])
        try pipeline.stop()
        XCTAssertTrue(platform.resources.isEmpty)
    }

    func testVerificationWritesSilenceAndNeverRunsEffects() throws {
        let platform = RecordingAudioPlatformClient()
        let processor = RecordingProcessor()
        let pipeline = platform.pipeline(processor: processor)
        try platform.start(pipeline, purpose: .verification(includeOwnProcess: true))
        let callback = try XCTUnwrap(platform.ioCallback)
        var left: [Float] = [7, 6]
        var right: [Float] = [5, 4]
        let input: [Float] = [1, 1]
        input.withUnsafeBufferPointer {
            callback([$0.baseAddress, $0.baseAddress], 2, &left, &right, 2)
        }
        XCTAssertEqual(left + right, [0, 0, 0, 0])
        XCTAssertEqual(processor.callCount, 0)
        try pipeline.stop()
    }
}

final class RecordingProcessor: StereoAudioProcessing {
    var cleanupCount = 0
    var callCount = 0
    func cleanupAfterIOStopped() { cleanupCount += 1 }
    func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>, inputChannelCount: Int,
        outputLeft: UnsafeMutablePointer<Float>, outputRight: UnsafeMutablePointer<Float>, frameCount: Int
    ) { callCount += 1 }
}

final class RecordingAudioPlatformClient: AudioPlatformClient {
    enum Stage { case defaultOutput, tap, wrongRate, aggregate, io, running }
    var failurePoint: Stage?
    private(set) var resources: [Stage] = []
    private(set) var tapRequests: [GlobalStereoTapRequest] = []
    private(set) var routings: [ResolvedOutputRouting] = []
    private(set) var verificationHandler: AudioCaptureVerificationHandler?
    private(set) var ioCallback: AudioIOCallback?
    private var outputHandler: DefaultOutputChangeHandler?
    var liveCount: Int { resources.contains(.running) ? 1 : 0 }
    var output: OutputDeviceDescriptor

    init(device: OutputDeviceDescriptor = profileDevice(id: 1, uid: "builtin", name: "Built-in")) {
        output = device
    }

    func pipeline(processor: RecordingProcessor = RecordingProcessor()) -> AudioPipeline {
        AudioPipeline(platform: self, processor: processor)
    }

    func start(_ pipeline: AudioPipeline, purpose: AudioPipelinePurpose = .processing) throws {
        guard case .resolved(let routing) = OutputRoutingResolver.resolve(output: output) else {
            return XCTFail("Invalid test route")
        }
        try pipeline.start(on: routing, purpose: purpose, verificationHandler: { _ in })
    }

    private func acquire(_ stage: Stage) throws {
        if failurePoint == stage { throw AudioRuntimeError.deviceLost }
        resources.append(stage)
    }

    private func release(_ stage: Stage) throws {
        XCTAssertEqual(resources.last, stage)
        if failurePoint == stage {
            failurePoint = nil
            throw AudioRuntimeError.cleanupFailed("busy")
        }
        _ = resources.popLast()
    }

    func defaultOutputDevice() throws -> OutputDeviceDescriptor {
        if failurePoint == .defaultOutput { throw AudioRuntimeError.noOutputDevice }
        return output
    }

    func observeDefaultOutput(_ handler: @escaping DefaultOutputChangeHandler) throws { outputHandler = handler }
    func stopObservingDefaultOutput() { outputHandler = nil }
    func emit(_ device: OutputDeviceDescriptor?) {
        if let device { output = device }
        outputHandler?(device)
    }
    func resolveOwnProcess() throws -> AudioProcessHandle { .init(value: 10) }
    func createGlobalStereoTap(_ request: GlobalStereoTapRequest) throws -> AudioTapHandle {
        XCTAssertTrue(resources.isEmpty, "Previous capture still owns the output")
        try acquire(.tap)
        tapRequests.append(request)
        return .init(value: UInt64(tapRequests.count))
    }
    func destroyTap(_ tap: AudioTapHandle) throws { try release(.tap) }
    func createPrivateAggregate(tap: AudioTapHandle, routing: ResolvedOutputRouting) throws -> PrivateAggregateHandle {
        try acquire(.aggregate)
        return .init(value: tap.value)
    }
    func destroyPrivateAggregate(_ aggregate: PrivateAggregateHandle) throws { try release(.aggregate) }
    func streamFormat(for tap: AudioTapHandle) throws -> AudioStreamFormat {
        .capturing(channels: tapRequests.last!.channelCount, sampleRate: failurePoint == .wrongRate ? 44_100 : output.nominalSampleRate)
    }
    func streamFormat(for aggregate: PrivateAggregateHandle) throws -> AudioStreamFormat {
        .capturing(channels: output.outputChannelCount, sampleRate: output.nominalSampleRate)
    }
    func createIO(
        aggregate: PrivateAggregateHandle, routing: ResolvedOutputRouting, callback: @escaping AudioIOCallback,
        verificationHandler: @escaping AudioCaptureVerificationHandler
    ) throws -> AudioIOHandle {
        try acquire(.io)
        routings.append(routing)
        self.ioCallback = callback
        self.verificationHandler = verificationHandler
        return .init(value: aggregate.value)
    }
    func startIO(_ io: AudioIOHandle) throws { try acquire(.running) }
    func stopIO(_ io: AudioIOHandle) throws { try release(.running) }
    func destroyIO(_ io: AudioIOHandle) throws { try release(.io) }
    func openAudioCapturePermissionSettings() {}
}
