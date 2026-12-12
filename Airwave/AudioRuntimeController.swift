import AppKit
import Foundation
import os

nonisolated struct AudioRuntimeEffectReadiness: Equatable, Sendable {
    let spatialReady: Bool
    let equalizerDefinition: EqualizerDefinition?
    let spatialError: String?

    init(spatialReady: Bool, equalizerDefinition: EqualizerDefinition?, spatialError: String? = nil) {
        self.spatialReady = spatialReady
        self.equalizerDefinition = equalizerDefinition
        self.spatialError = spatialError
    }

    var hasSelectedEffect: Bool { spatialReady || equalizerDefinition != nil }
}

nonisolated enum AudioRuntimeInvalidation { case spatial, equalizerTarget, output }

@MainActor
protocol OutputEffectProfilePreparing: AnyObject {
    func savedOutputChannels(for output: OutputDeviceDescriptor) -> StereoOutputChannels?
    func prepare(routing: ResolvedOutputRouting, completion: @escaping (AudioRuntimeEffectReadiness) -> Void)
    func cancelPreparation()
    func outputBecameUnsupportedOrUnavailable()
}

@MainActor
protocol AudioRuntimeScheduling: AnyObject {
    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> AudioRuntimeCancellation
}

nonisolated protocol AudioRuntimeCancellation: AnyObject { func cancel() }

nonisolated extension DispatchWorkItem: AudioRuntimeCancellation {}

@MainActor
final class DispatchRuntimeScheduler: AudioRuntimeScheduling {
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> AudioRuntimeCancellation {
        let item = DispatchWorkItem { MainActor.assumeIsolated { action() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
}

@MainActor
final class AudioRuntimeController {
    typealias PipelineFactory = () -> AudioPipelineControlling
    static let captureVerificationTimeout: TimeInterval = 2.5
    static let outputLossGracePeriod: TimeInterval = 1

    static let shared: AudioRuntimeController = {
        let platform = CoreAudioPlatformClient()
        let graph = AudioEffectGraph(spatial: HRIRManager.shared, equalizer: EqualizerManager.shared.runtimeEffect)
        return AudioRuntimeController(
            state: .shared,
            platform: platform,
            pipelineFactory: { AudioPipeline(platform: platform, processor: graph) },
            scheduler: DispatchRuntimeScheduler(),
            effectGraph: graph,
            stimulusPlayer: AVAudioProbeStimulusPlayer()
        )
    }()

    private let state: AudioRuntimeState
    private let platform: AudioPlatformClient
    private let pipelineFactory: PipelineFactory
    private let scheduler: AudioRuntimeScheduling
    private let effectGraph: AudioEffectGraphControlling?
    private let stimulusPlayer: AudioProbeStimulusPlaying
    private let retryDelays: [TimeInterval] = [1, 2, 4, 8, 15]

    private var pipeline: AudioPipelineControlling?
    private var retryToken: AudioRuntimeCancellation?
    private var stabilityToken: AudioRuntimeCancellation?
    private var stimulusToken: AudioRuntimeCancellation?
    private var verificationTimeoutToken: AudioRuntimeCancellation?
    private var outputLossToken: AudioRuntimeCancellation?
    private var retryAttempt = 0
    private var generation = 0
    private var effectReadiness = AudioRuntimeEffectReadiness(spatialReady: false, equalizerDefinition: nil)
    private var captureVerified = false
    private var captureProbeRequested = false
    private var explicitCaptureTest = false
    private var replayedAfterActivation = false
    private var appIsActive = true
    private var launched = false
    private var sleeping = false
    private var terminated = false
    private weak var profilePreparer: (any OutputEffectProfilePreparing)?
    private var desiredOutput: OutputDeviceDescriptor?
    private var desiredRouting: ResolvedOutputRouting?
    private var hasPreparedDesiredOutput = false

    private var hasExplicitOutputRouting: Bool { desiredRouting?.isExplicitAssignment == true }
    private var isRunning: Bool { launched && !sleeping && !terminated }
    private var requiresRouting: Bool { effectReadiness.hasSelectedEffect || hasExplicitOutputRouting }
    private var needsAudioPipeline: Bool { requiresRouting || captureProbeRequested }

    init(
        state: AudioRuntimeState,
        platform: AudioPlatformClient,
        pipelineFactory: @escaping PipelineFactory,
        scheduler: AudioRuntimeScheduling,
        effectGraph: AudioEffectGraphControlling? = nil,
        stimulusPlayer: AudioProbeStimulusPlaying? = nil
    ) {
        self.state = state
        self.platform = platform
        self.pipelineFactory = pipelineFactory
        self.scheduler = scheduler
        self.effectGraph = effectGraph
        self.stimulusPlayer = stimulusPlayer ?? AVAudioProbeStimulusPlayer()
    }

    func setProfilePreparer(_ preparer: (any OutputEffectProfilePreparing)?) { profilePreparer = preparer }

    func launch(presetReady: Bool, captureVerified: Bool? = nil) {
        launch(
            effectReadiness: AudioRuntimeEffectReadiness(spatialReady: presetReady, equalizerDefinition: nil),
            captureVerified: captureVerified
        )
    }

    func launch(effectReadiness: AudioRuntimeEffectReadiness, captureVerified: Bool? = nil) {
        guard !launched else {
            self.effectReadiness = effectReadiness
            if let captureVerified { self.captureVerified = captureVerified }
            reconcile()
            return
        }
        launched = true
        self.effectReadiness = effectReadiness
        self.captureVerified = captureVerified == true
        state.setCaptureAccess(self.captureVerified ? .verified : .unverified)
        do {
            try platform.observeDefaultOutput { [weak self] output in
                MainActor.assumeIsolated { self?.defaultOutputChanged(output) }
            }
        } catch {
            handleFailure(error, output: nil)
            return
        }
        if effectReadiness.hasSelectedEffect && !self.captureVerified { captureProbeRequested = true }
        reconcile()
    }

    func updateReadiness(_ effectReadiness: AudioRuntimeEffectReadiness, invalidation: AudioRuntimeInvalidation) {
        guard self.effectReadiness != effectReadiness else { return }
        self.effectReadiness = effectReadiness
        if invalidation == .equalizerTarget, let effectGraph, pipeline != nil, captureVerified {
            let result = effectGraph.updateEqualizer(definition: effectReadiness.equalizerDefinition)
            handleLiveEffectUpdate(result)
            return
        }
        restartAfterInvalidation()
    }

    func updateCurrentEqualizer(_ definition: EqualizerDefinition?) {
        updateReadiness(.init(spatialReady: effectReadiness.spatialReady, equalizerDefinition: definition,
                              spatialError: effectReadiness.spatialError), invalidation: .equalizerTarget)
    }

    var canUpdateSpatialLive: Bool {
        isRunning && pipeline != nil && captureVerified && state.status.isProcessing
    }

    var isDeferredTeardownPending: Bool { pipeline?.isDeferredTeardownPending == true }

    @discardableResult
    func updateSpatialLive(isReady: Bool) -> Bool {
        let next = AudioRuntimeEffectReadiness(spatialReady: isReady, equalizerDefinition: effectReadiness.equalizerDefinition)
        let live = canUpdateSpatialLive
        let changed = next != effectReadiness
        guard changed || (live && next.hasSelectedEffect) else { return false }
        effectReadiness = next
        let routingOnly = !next.hasSelectedEffect && hasExplicitOutputRouting
        if routingOnly { captureProbeRequested = false }
        guard routingOnly || (live && next.hasSelectedEffect) else {
            stopAndPublishInactive()
            return false
        }
        state.setHealthIssue(nil, for: .spatial)
        state.setHealthIssue(nil, for: .pipeline)
        guard live else {
            guard stopForInvalidation() else { return false }
            captureProbeRequested = !captureVerified
            reconcile()
            return false
        }
        state.publish(routingOnly ? .routing : .processing, output: state.currentOutput,
                      warning: routingOnly ? nil : state.warningMessage, captureAccess: .verified)
        scheduleStabilityReset(for: generation)
        return true
    }

    private func stopAndPublishInactive() {
        guard stopForInvalidation(.fadeToPassthrough) else { return }
        captureProbeRequested = false
        state.publish(.inactive, output: state.currentOutput)
    }

    func reprepareCurrentOutput() {
        guard isRunning else { return }
        restartAfterInvalidation(.reclaim)
    }

    private func restartAfterInvalidation(_ mode: StopMode = .immediate) {
        guard stopForInvalidation(mode) else { return }
        captureProbeRequested = explicitCaptureTest || (!captureVerified && requiresRouting)
        reconcile()
    }

    func presetDidChange(isReady: Bool) {
        updateReadiness(.init(spatialReady: isReady, equalizerDefinition: effectReadiness.equalizerDefinition),
                        invalidation: .spatial)
    }

    func presetActivationFailed(_ message: String) {
        let retainsRouting = hasExplicitOutputRouting
        let equalizerDefinition = retainsRouting ? effectReadiness.equalizerDefinition : nil
        effectReadiness = AudioRuntimeEffectReadiness(
            spatialReady: false,
            equalizerDefinition: equalizerDefinition,
            spatialError: message
        )
        state.setHealthIssue(.spatialPresetFailed(reason: message), for: .spatial)

        guard retainsRouting else {
            guard stopForInvalidation() else { return }
            state.publish(.nativePassthrough(reason: message), output: state.currentOutput)
            return
        }

        // An in-flight passive probe is still required to establish capture
        // access. Keep its owned pipeline alive; promotion will prepare the
        // now-dry graph from this same route snapshot.
        if !captureVerified, pipeline != nil, state.status == .starting { return }

        // On an already verified route, remove any failed spatial renderer
        // while keeping EQ (if selected) in the live graph. The pipeline is
        // already the owner of the same route, so no new IO candidate is
        // created or permitted around an existing one.
        if captureVerified, pipeline != nil, state.status.isProcessing {
            if let effectGraph {
                handleLiveEffectUpdate(effectGraph.updateEqualizer(definition: equalizerDefinition))
            } else {
                state.setHealthIssue(nil, for: .pipeline)
                state.publish(.routing, output: state.currentOutput, captureAccess: .verified)
            }
            return
        }

        // If the route is not live, rebuild through the normal generation,
        // permission-verification, and teardown path. Keep the UID assignment.
        reprepareCurrentOutput()
    }

    func retryNow() {
        retryAttempt = 0
        retryToken?.cancel()
        retryToken = nil
        captureProbeRequested = explicitCaptureTest || requiresRouting
        if captureProbeRequested { state.setCaptureAccess(.checking) }
        reconcile()
    }

    func requestSystemAudioAccess() {
        guard isRunning, !explicitCaptureTest else { return }
        guard stopForInvalidation() else { return }
        // Explicit tests always start from a fresh capture verification. Do
        // not let a previous processing session bypass the probe.
        explicitCaptureTest = true
        captureProbeRequested = true
        captureVerified = false
        replayedAfterActivation = false
        state.setCaptureAccess(.checking)
        reconcile()
    }

    /// Activation only retries pending public behavioral verification. No status API is queried.
    func refreshSystemAudioAccess() {
        appIsActive = true
        guard explicitCaptureTest, pipeline != nil, !replayedAfterActivation else { return }
        replayedAfterActivation = true
        scheduleStimulus(for: generation)
    }

    func applicationWillResignActive() {
        appIsActive = false
        replayedAfterActivation = false
        stopProbe()
    }

    private func stopProbe() {
        stimulusToken?.cancel()
        stimulusToken = nil
        verificationTimeoutToken?.cancel()
        verificationTimeoutToken = nil
        stimulusPlayer.stop()
    }

    func openSystemAudioRecordingSettings() {
        platform.openAudioCapturePermissionSettings()
    }

    func willSleep() {
        sleeping = true
        outputLossToken?.cancel()
        outputLossToken = nil
        guard stopForInvalidation() else { return }
        explicitCaptureTest = false
        captureProbeRequested = false
        state.publish(
            .nativePassthrough(reason: "Sleeping; native audio remains active."),
            output: desiredOutput,
            captureAccess: .unverified
        )
    }

    func didWake() {
        guard !terminated else { return }
        sleeping = false
        captureVerified = false
        captureProbeRequested = requiresRouting
        state.setCaptureAccess(.unverified)
        reconcile()
    }

    func terminate() {
        terminated = true
        outputLossToken?.cancel()
        outputLossToken = nil
        platform.stopObservingDefaultOutput()
        _ = stopForInvalidation()
        desiredRouting = nil
        state.setCurrentRouting(nil)
        state.publish(.unavailable("Airwave stopped"), captureAccess: .unverified)
    }

    private func defaultOutputChanged(_ output: OutputDeviceDescriptor?) {
        guard isRunning else { return }
        outputLossToken?.cancel()
        outputLossToken = nil
        // Same-device notifications still invalidate a changed format.
        if let output, let current = state.currentOutput, output.id == current.id,
           !output.hasProcessingFormatChange(from: current),
           pipeline != nil, state.status.isProcessing { return }
        desiredOutput = output
        desiredRouting = nil
        state.setCurrentRouting(nil)
        hasPreparedDesiredOutput = false
        guard stopForInvalidation() else { return }
        captureVerified = false
        captureProbeRequested = explicitCaptureTest || effectReadiness.hasSelectedEffect
        state.setCaptureAccess(.unverified)
        guard let output else {
            profilePreparer?.outputBecameUnsupportedOrUnavailable()
            state.publish(.recovering(reason: "Waiting for the new audio output…"), output: nil)
            let lossGeneration = generation
            outputLossToken = scheduler.schedule(after: Self.outputLossGracePeriod) { [weak self] in
                guard let self, self.generation == lossGeneration,
                      self.desiredOutput == nil, !self.sleeping, !self.terminated else { return }
                self.outputLossToken = nil
                self.state.setHealthIssue(.noUsableOutput, for: .output)
                self.state.publish(
                    .nativePassthrough(reason: "No usable output is currently available."),
                    output: nil,
                    captureAccess: .unverified
                )
            }
            return
        }
        state.setHealthIssue(nil, for: .output)
        transition(to: output)
    }

    private func reconcile() {
        guard isRunning else { return }
        if let desiredOutput, hasPreparedDesiredOutput {
            startIfNeeded(on: desiredOutput)
            return
        }
        guard profilePreparer != nil || effectReadiness.hasSelectedEffect || captureProbeRequested else {
            if let output = state.currentOutput { publishInactive(output: output) }
            else { state.publish(.inactive) }
            return
        }
        do { transition(to: try platform.defaultOutputDevice()) }
        catch { handleFailure(error, output: nil) }
    }

    private func transition(to output: OutputDeviceDescriptor) {
        desiredOutput = output
        guard let routing = resolveRouting(output) else { return }
        if !captureVerified,
           effectReadiness.hasSelectedEffect || routing.isExplicitAssignment {
            captureProbeRequested = true
        }
        hasPreparedDesiredOutput = false
        guard let profilePreparer else {
            hasPreparedDesiredOutput = true
            startIfNeeded(on: output)
            return
        }
        let preparationGeneration = generation
        state.publish(.starting, output: output)
        profilePreparer.prepare(routing: routing) { [weak self] readiness in
            guard let self, preparationGeneration == self.generation,
                  self.desiredOutput?.uid == output.uid,
                  self.desiredRouting == routing,
                  !self.sleeping, !self.terminated else { return }
            self.effectReadiness = readiness
            self.state.setHealthIssue(
                readiness.spatialError.map(RuntimeHealthIssue.spatialPresetFailed(reason:)),
                for: .spatial
            )
            self.hasPreparedDesiredOutput = true
            if !self.captureVerified {
                self.captureProbeRequested = self.explicitCaptureTest
                    || readiness.hasSelectedEffect
                    || routing.isExplicitAssignment
            }
            self.startIfNeeded(on: output)
        }
    }

    private func startIfNeeded(on output: OutputDeviceDescriptor) {
        guard needsAudioPipeline, let routing = desiredRouting else {
            publishInactive(output: output)
            return
        }
        start(on: routing)
    }

    private func publishInactive(output: OutputDeviceDescriptor) {
        if let error = effectReadiness.spatialError { state.publish(.nativePassthrough(reason: error), output: output) }
        else {
            state.setHealthIssue(nil, for: .spatial)
            state.publish(.inactive, output: output)
        }
    }

    private func start(on routing: ResolvedOutputRouting) {
        guard desiredRouting == routing else { return }
        let output = routing.device
        let purpose: AudioPipelinePurpose = captureProbeRequested && !captureVerified
            ? .verification(includeOwnProcess: explicitCaptureTest)
            : .processing
        // The effect graph is shared by the live and replacement pipelines.
        // Stop and clean up the old IO before prepare mutates graph state; if
        // stopping fails, retain the old pipeline and leave its graph untouched.
        guard stopLivePipeline() else { return }

        let preparation = effectGraph?.prepare(for: routing, equalizerDefinition: effectReadiness.equalizerDefinition)
        let warning = preparation?.equalizerWarning?.errorDescription
        if let preparation {
            publishEqualizerIssue(preparation.equalizerWarning)
            if purpose == .processing, preparation.noEffectCanRun, !routing.isExplicitAssignment {
                let reason = warning ?? "No compatible audio effect is available for this output."
                state.publish(.nativePassthrough(reason: reason), output: output)
                return
            }
        }
        let hasRunnableEffects = preparation.map { !$0.noEffectCanRun } ?? effectReadiness.hasSelectedEffect

        let currentGeneration = generation
        let candidate = pipelineFactory()
        let candidateIdentity = ObjectIdentifier(candidate)
        pipeline = candidate
        let captureAccess: AudioRuntimeState.CaptureAccess? = purpose == .processing
            ? nil : (explicitCaptureTest ? .checking : .unverified)
        state.publish(.starting, output: output, warning: warning, captureAccess: captureAccess)
        do {
            try candidate.start(on: routing, purpose: purpose) { [weak self] event in
                guard let self else { return }
                let work: @MainActor @Sendable () -> Void = {
                    self.handleCaptureVerification(event, purpose: purpose, generation: currentGeneration,
                                                   pipelineIdentity: candidateIdentity, routing: routing)
                }
                if Thread.isMainThread { MainActor.assumeIsolated { work() } }
                else { DispatchQueue.main.async(execute: work) }
            }
            guard currentGeneration == generation, !sleeping, !terminated else { try? candidate.stop(); return }
            if case .verification = purpose {
                guard !captureVerified else { return }
                state.setCaptureAccess(explicitCaptureTest ? .checking : .unverified)
                if explicitCaptureTest { scheduleStimulus(for: currentGeneration) }
            } else {
                clearCaptureAndPipelineIssuesAfterSuccess()
                state.publish(
                    hasRunnableEffects ? .processing : .routing,
                    output: output,
                    warning: warning,
                    captureAccess: .verified
                )
                scheduleStabilityReset(for: currentGeneration)
            }
        } catch {
            // The failed candidate still owns whatever it acquired; keep the
            // reference so cleanup retries target it and nothing replaces it
            // while its resources are live.
            pipeline = candidate
            do { try candidate.stop(); pipeline = nil }
            catch {
                state.publish(
                    .recovering(reason: "Releasing audio resources…"),
                    output: output,
                    captureAccess: captureAccess
                )
                scheduleCleanupRetry(error)
            }
            handleFailure(
                error,
                output: output,
                shouldScheduleRetry: !explicitCaptureTest && needsAudioPipeline
            )
        }
    }

    private func scheduleStimulus(for currentGeneration: Int) {
        stimulusToken?.cancel()
        stimulusToken = scheduler.schedule(after: 0.1) { [weak self] in
            guard let self, currentGeneration == self.generation, self.explicitCaptureTest, !self.sleeping, self.appIsActive else { return }
            self.stimulusToken = nil
            do { try self.stimulusPlayer.play() }
            catch { self.handleFailure(error, output: self.state.currentOutput) }
            self.scheduleVerificationTimeout(for: currentGeneration)
        }
    }

    private func scheduleVerificationTimeout(for currentGeneration: Int) {
        verificationTimeoutToken?.cancel()
        verificationTimeoutToken = scheduler.schedule(after: Self.captureVerificationTimeout) { [weak self] in
            guard let self, currentGeneration == self.generation, !self.captureVerified else { return }
            guard self.appIsActive else { return }
            self.captureProbeRequested = false
            self.explicitCaptureTest = false
            _ = self.stopForInvalidation()
            let reason = "Capture test timed out. Retry the test sound."
            self.state.setHealthIssue(.captureTestFailed(reason: reason), for: .capture)
            self.state.publish(.nativePassthrough(reason: reason), output: self.state.currentOutput,
                               captureAccess: .failed(reason: reason))
        }
    }

    private func handleCaptureVerification(
        _ event: AudioCaptureVerificationEvent,
        purpose: AudioPipelinePurpose,
        generation eventGeneration: Int,
        pipelineIdentity eventPipelineIdentity: ObjectIdentifier,
        routing: ResolvedOutputRouting
    ) {
        guard eventGeneration == generation,
              desiredRouting == routing,
              let currentPipeline = pipeline,
              ObjectIdentifier(currentPipeline) == eventPipelineIdentity else { return }
        let output = routing.device
        switch event {
        case .signalDetected:
            guard case .verification = purpose, !captureVerified else { return }
            captureVerified = true
            captureProbeRequested = false
            explicitCaptureTest = false
            stopProbe()
            guard stopLivePipeline() else {
                handleFailure(AudioRuntimeError.cleanupFailed("Stop verification pipeline"), output: output)
                return
            }
            clearCaptureAndPipelineIssuesAfterSuccess()
            state.setCaptureAccess(.verified)
            if needsAudioPipeline { start(on: routing) }
            else { state.publish(.inactive, output: output, captureAccess: .verified) }
        case .permissionDenied:
            handleFailure(AudioRuntimeError.permissionDenied, output: output)
        case .renderFailed(let status):
            handleFailure(
                AudioRuntimeError.ioStartFailed("Render system audio failed (OSStatus \(status))"),
                output: output,
                shouldScheduleRetry: !explicitCaptureTest && needsAudioPipeline
            )
        }
    }

    private func handleFailure(
        _ error: Error,
        output: OutputDeviceDescriptor?,
        shouldScheduleRetry: Bool = false
    ) {
        let wasExplicitCaptureTest = explicitCaptureTest
        let didStop = stopForInvalidation()
        if case AudioRuntimeError.permissionDenied = error {
            captureVerified = false
            captureProbeRequested = false
            explicitCaptureTest = false
            state.setHealthIssue(.permissionRequired, for: .permission)
            state.setHealthIssue(nil, for: .capture)
            state.setHealthIssue(nil, for: .pipeline)
            state.publish(.needsPermission, output: output, captureAccess: .permissionRequired)
            return
        }
        if case AudioRuntimeError.unsupportedOutput = error {
            let reason = output?.unsupportedProfileReason ?? "Unsupported output. Change output in macOS Settings."
            state.setHealthIssue(.unsupportedOutput(reason: reason), for: .output)
            state.publish(.nativePassthrough(reason: reason), output: output, captureAccess: .unverified)
            return
        }
        let reason = failureMessage(error)
        captureVerified = false
        captureProbeRequested = false
        explicitCaptureTest = false
        if error as? AudioRuntimeError == .noOutputDevice || error as? AudioRuntimeError == .deviceLost {
            state.setHealthIssue(.noUsableOutput, for: .output)
            state.publish(.nativePassthrough(reason: reason), output: output, captureAccess: .unverified)
        } else if wasExplicitCaptureTest {
            state.setHealthIssue(.captureTestFailed(reason: reason), for: .capture)
            state.publish(.nativePassthrough(reason: reason), output: output, captureAccess: .failed(reason: reason))
        } else {
            state.setHealthIssue(.audioPipelineFailed(reason: reason), for: .pipeline)
            state.publish(.nativePassthrough(reason: reason), output: output, captureAccess: .unverified)
            if shouldScheduleRetry && didStop {
                scheduleRetry(reason: reason, output: output)
            }
        }
    }

    private func resolveRouting(_ output: OutputDeviceDescriptor) -> ResolvedOutputRouting? {
        let savedChannels = profilePreparer?.savedOutputChannels(for: output)
        switch OutputRoutingResolver.resolve(output: output, channels: savedChannels) {
        case .resolved(let routing):
            desiredRouting = routing
            state.setCurrentRouting(routing)
            state.setHealthIssue(nil, for: .output)
            state.setHealthIssue(nil, for: .routing)
            return routing
        case .unsupported(let reason):
            desiredRouting = nil
            state.setCurrentRouting(nil)
            if output.isConfigurationEligible,
               let savedChannels,
               !OutputRoutingResolver.isValidDestination(savedChannels, output: output) {
                state.setHealthIssue(nil, for: .output)
                state.setHealthIssue(.invalidOutputRouting(reason: reason), for: .routing)
            } else {
                state.setHealthIssue(nil, for: .routing)
                state.setHealthIssue(.unsupportedOutput(reason: reason), for: .output)
            }
            state.publish(.nativePassthrough(reason: reason), output: output, captureAccess: .unverified)
            return nil
        }
    }

    private enum StopMode { case immediate, fadeToPassthrough, reclaim }

    private func stopForInvalidation(_ mode: StopMode = .immediate) -> Bool {
        generation += 1
        // Cancelling profile preparation would also deactivate a freshly reselected HRIR.
        if mode == .reclaim, pipeline?.isDeferredTeardownPending == true {
            pipeline?.reclaimPendingTeardown()
        } else {
            stopProbe()
            profilePreparer?.cancelPreparation()
        }
        hasPreparedDesiredOutput = false
        retryToken?.cancel()
        retryToken = nil
        stabilityToken?.cancel()
        stabilityToken = nil
        return stopLivePipeline(hold: mode == .fadeToPassthrough && !requiresRouting)
    }

    // Only a successful stop releases ownership. A retry must finish the same chain.
    private func stopLivePipeline(hold: Bool = false) -> Bool {
        guard let pipeline else { return true }
        do {
            if hold {
                try pipeline.stop(holdingPassthroughFade: true) { [weak self] error in
                    MainActor.assumeIsolated {
                        guard let self, self.pipeline === pipeline else { return }
                        if let error { self.scheduleCleanupRetry(error) }
                        else { self.releasePipeline() }
                    }
                }
            } else {
                try pipeline.stop()
                releasePipeline()
            }
            return true
        } catch {
            scheduleCleanupRetry(error)
            return false
        }
    }

    private func releasePipeline() {
        pipeline = nil
        state.setHealthIssue(nil, for: .recovery)
    }

    private func scheduleRetry(reason: String, output: OutputDeviceDescriptor?) {
        guard needsAudioPipeline, !sleeping, !terminated else { return }
        scheduleRecovery(reason: reason, output: output, cleanup: false)
    }

    private func scheduleCleanupRetry(_ error: Error) {
        AirwaveLog.audio.error("Audio teardown failed: \(String(describing: error), privacy: .public)")
        scheduleRecovery(reason: "Releasing audio resources.", output: desiredOutput, cleanup: true)
    }

    private func scheduleRecovery(reason: String, output: OutputDeviceDescriptor?, cleanup: Bool) {
        guard retryToken == nil else { return }
        let delay = retryDelays[min(retryAttempt, retryDelays.count - 1)]
        retryAttempt += 1
        let retryGeneration = generation
        let message = "\(reason) Retrying in \(Int(delay))s."
        if cleanup { state.setHealthIssue(.resourceRecovery(reason: message), for: .recovery) }
        state.publish(.recovering(reason: message), output: output)
        retryToken = scheduler.schedule(after: delay) { [weak self] in
            guard let self, self.generation == retryGeneration else { return }
            self.retryToken = nil
            if cleanup {
                guard self.stopForInvalidation() else { return }
                if self.requiresRouting && !self.explicitCaptureTest { self.captureProbeRequested = true }
            } else {
                self.captureProbeRequested = true
            }
            self.reconcile()
        }
    }

    private func scheduleStabilityReset(for currentGeneration: Int) {
        stabilityToken?.cancel()
        stabilityToken = scheduler.schedule(after: 30) { [weak self] in
            guard let self, self.generation == currentGeneration, self.state.status.isProcessing else { return }
            self.retryAttempt = 0
            self.stabilityToken = nil
        }
    }

    private func handleLiveEffectUpdate(_ result: AudioEffectPreparationResult) {
        publishEqualizerIssue(result.equalizerWarning)
        if result.noEffectCanRun, !effectReadiness.spatialReady {
            if hasExplicitOutputRouting {
                state.setHealthIssue(nil, for: .pipeline)
                state.publish(.routing, output: state.currentOutput, captureAccess: .verified)
                scheduleStabilityReset(for: generation)
                return
            }
            stopAndPublishInactive()
            return
        }
        state.setHealthIssue(nil, for: .pipeline)
        state.publish(.processing, output: state.currentOutput, warning: result.equalizerWarning?.errorDescription, captureAccess: .verified)
        scheduleStabilityReset(for: generation)
    }

    private func failureMessage(_ error: Error) -> String {
        switch error {
        case AudioRuntimeError.noOutputDevice, AudioRuntimeError.deviceLost:
            return "No usable output is currently available."
        case let error as AudioRuntimeError:
            switch error {
            case .tapCreationFailed(let reason), .aggregateCreationFailed(let reason), .ioCreationFailed(let reason), .ioStartFailed(let reason):
                return reason
            case .formatMismatch(let expected, let actual):
                return "Capture format mismatch (expected \(expected), actual \(actual))."
            default: return "Audio capture test failed safely."
            }
        default: return "Audio capture test failed safely."
        }
    }

    private func publishEqualizerIssue(_ warning: AudioEffectWarning?) {
        state.setHealthIssue(
            warning.map { .equalizerFailed(reason: $0.errorDescription ?? $0.reason) },
            for: .equalizer
        )
    }

    private func clearCaptureAndPipelineIssuesAfterSuccess() {
        state.setHealthIssue(nil, for: .permission)
        state.setHealthIssue(nil, for: .capture)
        state.setHealthIssue(nil, for: .pipeline)
        state.setHealthIssue(nil, for: .recovery)
    }
}

extension AudioRuntimeController: AudioRuntimeUserActions {}
