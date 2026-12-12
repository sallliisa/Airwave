import Foundation
import os

nonisolated enum AudioEffectKind: Hashable, Sendable {
    case spatial
    case equalizer
}

nonisolated struct AudioEffectWarning: Equatable, LocalizedError, Sendable {
    let filterLine: Int?
    let reason: String

    var errorDescription: String? {
        if let filterLine {
            return "Equalizer line \(filterLine): \(reason)"
        }
        return "Equalizer configuration: \(reason)"
    }
}

nonisolated struct AudioEffectPreparationResult: Equatable, Sendable {
    let runnableEffects: Set<AudioEffectKind>
    let equalizerWarning: AudioEffectWarning?

    var noEffectCanRun: Bool { runnableEffects.isEmpty }
}

nonisolated enum EqualizerAudioEffectError: Error, Equatable, LocalizedError, Sendable {
    case invalidFilter(line: Int?, reason: String)
    case invalidSampleRate
    case unavailable(String)

    var filterLine: Int? {
        if case .invalidFilter(let line, _) = self { return line }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .invalidFilter(_, let reason): reason
        case .invalidSampleRate: "Output sample rate is invalid."
        case .unavailable(let reason): reason
        }
    }
}

nonisolated protocol AudioSpatialEffect: AnyObject {
    func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Bool
    var isReady: Bool { get }
    func cleanupAfterIOStopped()
}

extension AudioSpatialEffect { nonisolated func cleanupAfterIOStopped() {} }

nonisolated protocol AudioEqualizerEffect: AnyObject {
    /// Operates on the stereo binaural signal downstream of the spatial stage.
    func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>?,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    )
    func prepare(definition: EqualizerDefinition?, sampleRate: Double) throws
    func prepare(definition: EqualizerDefinition?, routing: ResolvedOutputRouting) throws
    func setTarget(definition: EqualizerDefinition?) throws
    var hasConfiguredEffect: Bool { get }
    var isBypassed: Bool { get }
    func cleanupAfterIOStopped()
}

extension AudioEqualizerEffect {
    nonisolated func prepare(definition: EqualizerDefinition?, routing: ResolvedOutputRouting) throws {
        try prepare(definition: definition, sampleRate: routing.sampleRate)
    }
    nonisolated var isBypassed: Bool { false }
    nonisolated var hasConfiguredEffect: Bool { true }
    nonisolated func cleanupAfterIOStopped() {}
}

nonisolated protocol AudioEffectGraphControlling: AnyObject {
    func prepare(
        for routing: ResolvedOutputRouting,
        equalizerDefinition: EqualizerDefinition?
    ) -> AudioEffectPreparationResult
    func updateEqualizer(definition: EqualizerDefinition?) -> AudioEffectPreparationResult
}

extension AudioEffectGraphControlling {
    /// Convenience for callers that use the device's automatic default route.
    func prepare(
        for output: OutputDeviceDescriptor,
        equalizerDefinition: EqualizerDefinition?
    ) -> AudioEffectPreparationResult {
        guard case .resolved(let routing) = OutputRoutingResolver.resolve(output: output) else {
            return AudioEffectPreparationResult(runnableEffects: [], equalizerWarning: nil)
        }
        return prepare(for: routing, equalizerDefinition: equalizerDefinition)
    }
}

/// Composes spatial processing and EQ while keeping resource ownership in AudioPipeline.
nonisolated final class AudioEffectGraph: StereoAudioProcessing, AudioEffectGraphControlling {
    private struct EqualizerActivation {
        var active = false
        var generation: UInt64 = 0
    }
    static let maximumCallbackFrames = ParametricEqualizerProcessor.maximumCallbackFrames

    private let spatial: any AudioSpatialEffect
    private let equalizer: any AudioEqualizerEffect
    private let spatialLeftScratch: UnsafeMutablePointer<Float>
    private let spatialRightScratch: UnsafeMutablePointer<Float>
    private let maxFramesPerCallback: Int
    private var outputHeadroom = ProcessedOutputHeadroom()
    /// Resolved per-output speaker identity of every captured channel; used to
    /// fold down before the first prepare resolves a device layout.
    private var inputSpeakers: [VirtualSpeaker] = [.FL, .FR]
    private let equalizerActiveLock = OSAllocatedUnfairLock<EqualizerActivation>(initialState: .init())
    private var audioThreadActivation = EqualizerActivation()

    init(
        spatial: any AudioSpatialEffect,
        equalizer: any AudioEqualizerEffect,
        maxFramesPerCallback: Int = AudioEffectGraph.maximumCallbackFrames
    ) {
        precondition(maxFramesPerCallback > 0 && maxFramesPerCallback <= Self.maximumCallbackFrames)
        self.spatial = spatial
        self.equalizer = equalizer
        self.maxFramesPerCallback = maxFramesPerCallback
        self.spatialLeftScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFramesPerCallback)
        self.spatialRightScratch = UnsafeMutablePointer<Float>.allocate(capacity: maxFramesPerCallback)
    }

    deinit {
        spatialLeftScratch.deallocate()
        spatialRightScratch.deallocate()
    }

    func prepare(
        for routing: ResolvedOutputRouting,
        equalizerDefinition: EqualizerDefinition?
    ) -> AudioEffectPreparationResult {
        outputHeadroom.prepare(sampleRate: routing.sampleRate)
        inputSpeakers = routing.inputLayout.channels
        return configureEqualizer(equalizerDefinition, routing: routing)
    }

    func updateEqualizer(definition: EqualizerDefinition?) -> AudioEffectPreparationResult {
        configureEqualizer(definition, routing: nil)
    }

    private func configureEqualizer(
        _ definition: EqualizerDefinition?, routing: ResolvedOutputRouting?
    ) -> AudioEffectPreparationResult {
        let updating = routing == nil
        var warning: AudioEffectWarning?
        let configured: Bool
        do {
            if let routing {
                try equalizer.prepare(definition: definition, routing: routing)
            } else {
                try equalizer.setTarget(definition: definition)
            }
            configured = definition != nil && equalizer.hasConfiguredEffect
        } catch {
            // A rejected live update keeps the previous audible target.
            configured = updating
            let failure = error as? EqualizerAudioEffectError
            warning = AudioEffectWarning(filterLine: failure?.filterLine,
                                         reason: failure?.errorDescription ?? error.localizedDescription)
        }

        // A live removal still needs the callback to ramp to unity.
        setEqualizerActive(updating || configured)
        var effects: Set<AudioEffectKind> = spatial.isReady ? [.spatial] : []
        if configured { effects.insert(.equalizer) }
        return AudioEffectPreparationResult(runnableEffects: effects, equalizerWarning: warning)
    }

    private func setEqualizerActive(_ active: Bool) {
        equalizerActiveLock.withLock { state in
            state.generation &+= 1
            state.active = active
        }
    }

    // BEGIN REALTIME CALLBACK
    func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(frameCount <= maxFramesPerCallback)
        if let published = equalizerActiveLock.withLockIfAvailable({ $0 }) {
            audioThreadActivation = published
        }
        let useEQ = audioThreadActivation.active
        let left = useEQ ? spatialLeftScratch : outputLeft
        let right = useEQ ? spatialRightScratch : outputRight
        let spatialRendered = spatial.process(
            inputChannels: inputChannels, inputChannelCount: inputChannelCount,
            outputLeft: left, outputRight: right, frameCount: frameCount
        )
        if !spatialRendered {
            StereoDownmixGains.downmix(
                inputChannels: inputChannels, inputChannelCount: inputChannelCount,
                inputOffset: 0, inputSpeakers: inputSpeakers,
                outputLeft: outputLeft, outputRight: outputRight, frameCount: frameCount
            )
        }
        guard spatialRendered || useEQ else {
            outputHeadroom.reset()
            return
        }
        if useEQ {
            equalizer.process(
                inputLeft: spatialRendered ? left : outputLeft, inputRight: spatialRendered ? right : outputRight,
                outputLeft: outputLeft, outputRight: outputRight, frameCount: frameCount
            )
        }
        outputHeadroom.apply(left: outputLeft, right: outputRight, frameCount: frameCount)
        if useEQ && equalizer.isBypassed {
            let observedGeneration = audioThreadActivation.generation
            equalizerActiveLock.withLockIfAvailable { state in
                if state.generation == observedGeneration { state.active = false }
            }
        }
    }
    // END REALTIME CALLBACK

    func cleanupAfterIOStopped() {
        spatial.cleanupAfterIOStopped()
        equalizer.cleanupAfterIOStopped()
        setEqualizerActive(false)
        audioThreadActivation = EqualizerActivation()
        outputHeadroom.reset()
    }
}

extension HRIRManager: AudioSpatialEffect {
    nonisolated var isReady: Bool { hasPublishedRendererForControl() }

    nonisolated func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Bool {
        processAudio(
            inputChannels: inputChannels,
            inputChannelCount: inputChannelCount,
            leftOutput: outputLeft,
            rightOutput: outputRight,
            frameCount: frameCount
        )
    }
}
