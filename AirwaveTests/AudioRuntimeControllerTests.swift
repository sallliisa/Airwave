import XCTest
@testable import Airwave

@MainActor
final class AudioRuntimeControllerTests: XCTestCase {
    private let state = AudioRuntimeState()
    private let platform = RecordingAudioPlatformClient()
    private let clock = RuntimeClock()
    private let probe = Probe()
    private lazy var controller = AudioRuntimeController(
        state: state, platform: platform, pipelineFactory: { [platform] in platform.pipeline() },
        scheduler: clock, stimulusPlayer: probe)

    func testOnlyVerifiedPlaybackMutesNativeAudio() throws {
        controller.launch(presetReady: true)
        XCTAssertEqual(state.captureAccess, .unverified)
        XCTAssertFalse(state.isSetupHealthy)
        XCTAssertEqual(platform.tapRequests.first?.excludedProcesses, [try platform.resolveOwnProcess()])
        XCTAssertEqual(platform.tapRequests.first?.muteBehavior, .unmuted)
        XCTAssertEqual(probe.playCount, 0)

        let verify = try XCTUnwrap(platform.verificationHandler)
        verify(.signalDetected)
        XCTAssertEqual(state.status, .processing)
        XCTAssertTrue(state.isSetupHealthy)
        XCTAssertEqual(platform.tapRequests.last?.muteBehavior, .mutedWhenTapped)
        verify(.renderFailed(-50))
        XCTAssertEqual(state.status, .processing)

        platform.verificationHandler?(.renderFailed(-50))
        XCTAssertTrue(platform.resources.isEmpty)
        guard case .recovering = state.status else { return XCTFail("Expected recovery") }
        clock.advance()
        XCTAssertEqual(platform.tapRequests.last?.muteBehavior, .unmuted)
        platform.verificationHandler?(.signalDetected)
        XCTAssertEqual(state.status, .processing)
        XCTAssertTrue(state.healthIssues.isEmpty)
    }

    func testDeniedRetestCannotBeVerifiedByAnOldCallback() throws {
        controller.launch(presetReady: true, captureVerified: true)
        let stale = try XCTUnwrap(platform.verificationHandler)
        controller.requestSystemAudioAccess()
        platform.verificationHandler?(.permissionDenied)
        stale(.signalDetected)
        clock.advance()
        XCTAssertEqual(state.status, .needsPermission)
        XCTAssertEqual(state.captureAccess, .permissionRequired)
        XCTAssertEqual(state.healthIssues, [.permissionRequired])
        XCTAssertTrue(platform.resources.isEmpty)

        controller.requestSystemAudioAccess()
        platform.verificationHandler?(.signalDetected)
        XCTAssertEqual(state.captureAccess, .verified)
        XCTAssertTrue(state.healthIssues.isEmpty)
    }

    func testExplicitProbeReplaysAfterActivationAndTimesOutOnSilence() {
        controller.launch(presetReady: false)
        controller.requestSystemAudioAccess()
        controller.requestSystemAudioAccess()
        XCTAssertEqual(platform.tapRequests.count, 1)
        XCTAssertEqual(platform.tapRequests.first?.excludedProcesses, [])
        XCTAssertEqual(platform.tapRequests.first?.muteBehavior, .unmuted)
        clock.advance()
        XCTAssertEqual(probe.playCount, 1)
        controller.applicationWillResignActive()
        controller.refreshSystemAudioAccess()
        clock.advance()
        XCTAssertEqual(probe.playCount, 2)
        XCTAssertEqual(state.captureAccess, .checking)
        clock.advance()
        guard case .failed(let reason) = state.captureAccess else { return XCTFail("Expected timeout") }
        XCTAssertEqual(state.healthIssues, [.captureTestFailed(reason: reason)])
        XCTAssertTrue(platform.resources.isEmpty)
    }

    func testRateChangeWaitsForStuckIOThenReclaimsTheOutput() {
        controller.launch(presetReady: true, captureVerified: true)
        platform.emit(platform.output)
        platform.failurePoint = .running
        platform.emit(profileDevice(id: 1, uid: "builtin", name: "Built-in", rate: 44_100))
        XCTAssertEqual(platform.tapRequests.count, 1)
        XCTAssertEqual(platform.liveCount, 1)
        guard case .recovering = state.status else { return XCTFail("Expected cleanup retry") }
        clock.advance()
        XCTAssertEqual(platform.tapRequests.count, 2)
        XCTAssertEqual(platform.routings.last?.sampleRate, 44_100)
        XCTAssertEqual(state.status, .processing)
    }

    func testSleepWakeAndOutputLossRequireFreshVerification() {
        controller.launch(presetReady: true, captureVerified: true)
        controller.willSleep()
        XCTAssertTrue(platform.resources.isEmpty)
        controller.didWake()
        XCTAssertEqual(state.captureAccess, .unverified)
        platform.verificationHandler?(.signalDetected)
        XCTAssertEqual(state.status, .processing)

        platform.emit(nil)
        XCTAssertFalse(state.hasBlockingHealthIssue)
        clock.advance()
        XCTAssertEqual(state.healthIssues, [.noUsableOutput])
        platform.emit(profileDevice(id: 2, uid: "usb", name: "USB"))
        XCTAssertFalse(state.hasBlockingHealthIssue)
        XCTAssertEqual(state.currentOutput?.uid, "usb")
        XCTAssertEqual(state.captureAccess, .unverified)
        controller.terminate()
        XCTAssertTrue(platform.resources.isEmpty)
    }

    func testSavedOutputPairRoutesWithoutEffectsUntilDeviceLosesChannels() {
        let profile = RoutingProfile()
        controller.setProfilePreparer(profile)
        platform.output = profileDevice(id: 1, uid: "builtin", name: "Built-in", channels: 4)
        controller.launch(presetReady: false)
        platform.verificationHandler?(.signalDetected)
        XCTAssertEqual(state.status, .routing)
        XCTAssertEqual(platform.routings.last?.outputChannels, profile.channels)
        XCTAssertTrue(state.isSetupHealthy)

        platform.emit(profileDevice(id: 1, uid: "builtin", name: "Built-in"))
        XCTAssertTrue(platform.resources.isEmpty)
        XCTAssertNil(state.currentRouting)
        XCTAssertFalse(state.isSetupHealthy)
        XCTAssertEqual(state.healthIssues.map(\.category), [.routing])
    }
}

@MainActor
private final class RuntimeClock: AudioRuntimeScheduling {
    private var work: [DispatchWorkItem] = []
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> AudioRuntimeCancellation {
        let item = DispatchWorkItem { action() }
        work.append(item)
        return item
    }

    func advance() {
        let due = work
        work.removeAll()
        for item in due where !item.isCancelled { item.perform() }
    }
}

@MainActor
private final class Probe: AudioProbeStimulusPlaying {
    var playCount = 0
    func play() throws { playCount += 1 }
    func stop() {}
}

@MainActor
private final class RoutingProfile: OutputEffectProfilePreparing {
    let channels = StereoOutputChannels(left: 4, right: 2)
    func savedOutputChannels(for output: OutputDeviceDescriptor) -> StereoOutputChannels? { channels }
    func prepare(routing: ResolvedOutputRouting, completion: @escaping (AudioRuntimeEffectReadiness) -> Void) {
        completion(.init(spatialReady: false, equalizerDefinition: nil))
    }
    func cancelPreparation() {}
    func outputBecameUnsupportedOrUnavailable() {}
}
