import Foundation
import os

nonisolated protocol StereoAudioProcessing: AnyObject {
    func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    )
    func cleanupAfterIOStopped()
}

extension StereoAudioProcessing { nonisolated func cleanupAfterIOStopped() {} }

nonisolated protocol AudioPipelineControlling: AnyObject {
    func start(on routing: ResolvedOutputRouting, purpose: AudioPipelinePurpose,
               verificationHandler: @escaping AudioCaptureVerificationHandler) throws
    func stop() throws
    func stop(holdingPassthroughFade hold: Bool, onTeardownComplete: ((Error?) -> Void)?) throws
    var isDeferredTeardownPending: Bool { get }
    @discardableResult func reclaimPendingTeardown() -> Bool
}

nonisolated extension AudioPipelineControlling {
    var isDeferredTeardownPending: Bool { false }
    @discardableResult func reclaimPendingTeardown() -> Bool { false }

    func stop(holdingPassthroughFade hold: Bool, onTeardownComplete: ((Error?) -> Void)?) throws {
        try stop()
        onTeardownComplete?(nil)
    }

    func start(on output: OutputDeviceDescriptor, purpose: AudioPipelinePurpose = .processing,
               verificationHandler: @escaping AudioCaptureVerificationHandler = { _ in }) throws {
        switch OutputRoutingResolver.resolve(output: output) {
        case .resolved(let routing):
            try start(on: routing, purpose: purpose, verificationHandler: verificationHandler)
        case .unsupported(let reason):
            throw AudioRuntimeError.unsupportedOutput(reason)
        }
    }

    func start(on output: OutputDeviceDescriptor, muteBehavior: AudioTapMuteBehavior,
               verificationHandler: @escaping AudioCaptureVerificationHandler) throws {
        let purpose: AudioPipelinePurpose = muteBehavior == .unmuted ? .verification(includeOwnProcess: true) : .processing
        try start(on: output, purpose: purpose, verificationHandler: verificationHandler)
    }
}

/// Owns one strict tap -> private aggregate -> I/O lifecycle.
nonisolated final class AudioPipeline: AudioPipelineControlling {
    private let platform: AudioPlatformClient
    private let processor: StereoAudioProcessing

    private var tap: AudioTapHandle?
    private var aggregate: PrivateAggregateHandle?
    private var io: AudioIOHandle?
    private var ioStarted = false

    init(platform: AudioPlatformClient, processor: StereoAudioProcessing) {
        self.platform = platform
        self.processor = processor
    }

    convenience init(processor: StereoAudioProcessing) {
        self.init(platform: CoreAudioPlatformClient(), processor: processor)
    }

    deinit {
        try? stop()
    }

    func start() throws {
        try start(on: platform.defaultOutputDevice())
    }

    func start(
        on routing: ResolvedOutputRouting,
        purpose: AudioPipelinePurpose,
        verificationHandler: @escaping AudioCaptureVerificationHandler
    ) throws {
        guard tap == nil, aggregate == nil, io == nil else { return }
        let pipelineID = ObjectIdentifier(self)
        AirwaveLog.audio.info("Pipeline start: stage=defaultOutput (\(String(describing: pipelineID))).")
        do {
            guard OutputRoutingResolver.isValid(routing) else {
                throw AudioRuntimeError.unsupportedOutput(routing.device.name)
            }

            let includeSelf = purpose == .verification(includeOwnProcess: true)
            let request = GlobalStereoTapRequest(
                excludedProcesses: includeSelf ? [] : [try platform.resolveOwnProcess()],
                routing: routing,
                muteBehavior: purpose == .processing ? .mutedWhenTapped : .unmuted
            )
            let createdTap = try platform.createGlobalStereoTap(request)
            tap = createdTap
            AirwaveLog.audio.info("Pipeline start: created tap \(createdTap.value) (\(String(describing: pipelineID))).")

            let tapFormat = try platform.streamFormat(for: createdTap)
            let expectedTap = AudioStreamFormat.capturing(channels: routing.nativeWidth, sampleRate: routing.sampleRate)
            guard tapFormat.isFloat32CaptureCompatible(with: expectedTap) else {
                throw AudioRuntimeError.formatMismatch(expected: expectedTap, actual: tapFormat)
            }

            let createdAggregate = try platform.createPrivateAggregate(tap: createdTap, routing: routing)
            aggregate = createdAggregate
            AirwaveLog.audio.info("Pipeline start: created aggregate \(createdAggregate.value) (\(String(describing: pipelineID))).")

            let aggregateFormat = try platform.streamFormat(for: createdAggregate)
            let expectedOutput = AudioStreamFormat.capturing(
                channels: routing.device.outputChannelCount,
                sampleRate: routing.sampleRate
            )
            guard aggregateFormat.matchesChannelCountAndSampleRate(of: expectedOutput) else {
                throw AudioRuntimeError.formatMismatch(expected: expectedOutput, actual: aggregateFormat)
            }

            let callback: AudioIOCallback
            switch purpose {
            case .processing:
                callback = processor.process
            case .verification:
                callback = { _, _, left, right, frames in
                    StereoCallbackBridge.zero(left: left, right: right, frameCount: frames)
                }
            }
            let createdIO = try platform.createIO(aggregate: createdAggregate, routing: routing,
                                                  callback: callback, verificationHandler: verificationHandler)
            io = createdIO
            AirwaveLog.audio.info("Pipeline start: created IO \(createdIO.value) (\(String(describing: pipelineID))).")
            try platform.startIO(createdIO)
            ioStarted = true
            AirwaveLog.audio.info("Pipeline start complete (pipeline \(String(describing: pipelineID)), IO \(createdIO.value), aggregate \(createdAggregate.value), tap \(createdTap.value)).")
        } catch {
            AirwaveLog.audio.error("Pipeline start failed: \(String(describing: error), privacy: .public) (\(String(describing: pipelineID))); unwinding.")
            try? stop()
            throw error
        }
    }

    nonisolated(unsafe) static var passthroughHoldInterval: TimeInterval = 0.5
    private var pendingHold: UUID?
    var isDeferredTeardownPending: Bool { pendingHold != nil }

    @discardableResult
    func reclaimPendingTeardown() -> Bool {
        guard pendingHold != nil else { return false }
        pendingHold = nil
        return true
    }

    func stop() throws {
        try stop(holdingPassthroughFade: false, onTeardownComplete: nil)
    }

    func stop(holdingPassthroughFade hold: Bool, onTeardownComplete: ((Error?) -> Void)?) throws {
        guard pendingHold == nil else {
            throw AudioRuntimeError.cleanupFailed("Pipeline teardown already scheduled")
        }
        if let io, ioStarted {
            try platform.stopIO(io)
            ioStarted = false
            processor.cleanupAfterIOStopped()
        }
        guard hold, tap != nil || aggregate != nil || io != nil else {
            try releaseResources()
            onTeardownComplete?(nil)
            return
        }

        // Keep the tap registered while the native output is muted. Each timer
        // retains the pipeline but may only release the chain for its own hold.
        let token = UUID()
        pendingHold = token
        let teardown = DispatchWorkItem { [self] in
            guard pendingHold == token else {
                onTeardownComplete?(nil)
                return
            }
            pendingHold = nil
            do {
                try releaseResources()
                onTeardownComplete?(nil)
            } catch {
                AirwaveLog.audioRuntime.error("Deferred pipeline teardown failed: \(String(describing: error), privacy: .public)")
                onTeardownComplete?(error)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.passthroughHoldInterval, execute: teardown)
    }

    // A failure leaves the failed handle and its dependencies intact for retry.
    private func releaseResources() throws {
        if let io {
            try platform.destroyIO(io)
            self.io = nil
        }
        if let aggregate {
            try platform.destroyPrivateAggregate(aggregate)
            self.aggregate = nil
        }
        if let tap {
            try platform.destroyTap(tap)
            self.tap = nil
        }
    }
}
