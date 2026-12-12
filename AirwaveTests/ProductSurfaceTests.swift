import XCTest
@testable import Airwave

@MainActor
final class ProductSurfaceTests: XCTestCase {
    private func checkLaunch(_ event: LaunchWindowEvent, initial: LaunchWindowAction, completed: LaunchWindowAction,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(LaunchWindowPolicy.action(for: event, setupIsComplete: false), initial, file: file, line: line)
        XCTAssertEqual(LaunchWindowPolicy.action(for: event, setupIsComplete: true), completed, file: file, line: line)
    }

    func testLoginItemLaunchNeverPresentsWindow() { checkLaunch(.loginItemLaunch, initial: .none, completed: .none) }

    func testExplicitColdLaunchPresentsSetupOrSettingsRegardlessOfMenuBar() {
        checkLaunch(.userColdOpen, initial: .setup, completed: .settings)
    }

    func testSubsequentOpenPresentsSetupOrSettingsRegardlessOfMenuBar() {
        checkLaunch(.userReopen, initial: .setup, completed: .settings)
    }

    func testAppleEventDescriptorRoutingUsesMarkerAndTrustedSenderPrecedence() {
        let event = applicationEvent(id: kAEOpenApplication, loginItem: true)

        XCTAssertEqual(LaunchWindowAppleEventClassifier.event(for: event), .loginItemLaunch)
        let login = LaunchWindowAppleEventClassifier.loginWindowBundleIdentifier
        for id in [kAEOpenApplication, kAEReopenApplication] {
            XCTAssertEqual(LaunchWindowAppleEventClassifier.event(for: applicationEvent(id: id),
                                                                  senderBundleIdentifier: login), .loginItemLaunch)
        }
        for sender in [String?("com.apple.finder"), "com.apple.dock", "com.apple.Spotlight", nil] {
            XCTAssertEqual(
                LaunchWindowAppleEventClassifier.event(
                    for: applicationEvent(id: kAEOpenApplication), senderBundleIdentifier: sender), .userColdOpen)
        }
        XCTAssertEqual(
            LaunchWindowAppleEventClassifier.event(
                for: applicationEvent(id: kAEReopenApplication), senderBundleIdentifier: "com.apple.finder"),
            .userReopen)
    }

    func testAppDelegateResolvesSenderOnceBeforeClassifying() {
        let router = AppleEventRouterFake()
        let resolver = AppleEventSenderResolverFake(bundleIdentifier: LaunchWindowAppleEventClassifier.loginWindowBundleIdentifier)
        let delegate = AppDelegate(appleEventRouter: router, senderResolver: resolver)
        let event = applicationEvent(id: kAEOpenApplication)

        delegate.handleOpenApplicationEvent(event, withReplyEvent: event)

        XCTAssertEqual(resolver.resolutionCount, 1)
        XCTAssertEqual(
            LaunchWindowAppleEventClassifier.event(for: event, senderBundleIdentifier: resolver.bundleIdentifier),
            .loginItemLaunch)
    }

    func testSystemSenderResolverReturnsNilWhenSenderPIDIsMissing() {
        XCTAssertNil(SystemAppleEventSenderResolver().bundleIdentifier(for: applicationEvent(id: kAEOpenApplication)))
    }

    private func makeWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                 styleMask: [.titled, .closable], backing: .buffered, defer: true)
    }

    private typealias Focus = ApplicationLifecycleCoordinator.FocusWindowState
    private let focused = Focus(isKeyWindow: true, isMiniaturized: false, isOnActiveSpace: true)
    private let inactive = Focus(isKeyWindow: false, isMiniaturized: false, isOnActiveSpace: true)
    private let offSpace = Focus(isKeyWindow: false, isMiniaturized: false, isOnActiveSpace: false)

    func testSpaceReturnRestoresTheExactTrackedWindowThatLeft() {
        let settingsWindow = makeWindow()
        settingsWindow.identifier = SettingsWindowPresenter.windowIdentifier
        let secondaryWindow = makeWindow()

        let settingsID = ObjectIdentifier(settingsWindow)
        let secondaryID = ObjectIdentifier(secondaryWindow)
        let application = ApplicationLifecycleApplicationFake()
        application.states = [settingsID: focused, secondaryID: focused]
        application.windows = [secondaryWindow, settingsWindow]
        var restoredWindows: [NSWindow] = []
        var activationCount = 0
        let coordinator = ApplicationLifecycleCoordinator(
            application: application, observeWindows: false,
            focusWindowState: { [inactive] in application.states[ObjectIdentifier($0)] ?? inactive },
            activateApplication: { activationCount += 1 }, restoreWindow: { restoredWindows.append($0) })

        coordinator.applicationWillResignActive()
        application.states[settingsID] = offSpace
        application.states[secondaryID] = focused
        coordinator.handleActiveSpaceDidChange()

        application.states[settingsID] = inactive
        coordinator.handleActiveSpaceDidChange()

        XCTAssertEqual(restoredWindows.map(ObjectIdentifier.init), [settingsID])
        XCTAssertEqual(activationCount, 1)
    }

    func testSpaceReturnDoesNotRestoreAnotherWindowAfterDepartingWindowCloses() {
        let settingsWindow = makeWindow()
        settingsWindow.identifier = SettingsWindowPresenter.windowIdentifier
        let secondaryWindow = makeWindow()

        let settingsID = ObjectIdentifier(settingsWindow)
        let secondaryID = ObjectIdentifier(secondaryWindow)
        let application = ApplicationLifecycleApplicationFake()
        application.states = [settingsID: focused, secondaryID: focused]
        application.windows = [secondaryWindow, settingsWindow]
        var restoredWindows: [NSWindow] = []
        let coordinator = ApplicationLifecycleCoordinator(
            application: application, observeWindows: false, focusWindowState: { application.states[ObjectIdentifier($0)]! },
            activateApplication: {}, restoreWindow: { restoredWindows.append($0) })

        coordinator.applicationWillResignActive()
        application.states[settingsID] = offSpace
        coordinator.handleActiveSpaceDidChange()
        coordinator.handleTrackedWindowInvalidation(settingsWindow)

        application.states[secondaryID] = focused
        coordinator.handleActiveSpaceDidChange()

        XCTAssertTrue(restoredWindows.isEmpty)
    }

    func testUnpreparedTerminationIsCancelled() {
        let application = ApplicationLifecycleApplicationFake()
        let coordinator = ApplicationLifecycleCoordinator(application: application, observeWindows: false)

        XCTAssertEqual(coordinator.terminationReply(), .terminateCancel)
        XCTAssertEqual(application.terminateCallCount, 0)
    }

    func testUpdateRelaunchTerminationIsAllowedWithoutRequestingTermination() {
        let application = ApplicationLifecycleApplicationFake()
        let coordinator = ApplicationLifecycleCoordinator(application: application, observeWindows: false)

        coordinator.beginUpdateRelaunchTermination()

        XCTAssertEqual(coordinator.terminationReply(), .terminateNow)
        XCTAssertEqual(application.terminateCallCount, 0)
    }

    func testUpdateRelaunchTerminationAuthorizationIsOneShot() {
        let application = ApplicationLifecycleApplicationFake()
        let coordinator = ApplicationLifecycleCoordinator(application: application, observeWindows: false)

        coordinator.beginUpdateRelaunchTermination()

        XCTAssertEqual(coordinator.terminationReply(), .terminateNow)
        XCTAssertEqual(coordinator.terminationReply(), .terminateCancel)
    }

    func testExplicitQuitStillTerminatesOnceAndAllowsFollowingReply() {
        let application = ApplicationLifecycleApplicationFake()
        let coordinator = ApplicationLifecycleCoordinator(application: application, observeWindows: false)

        coordinator.requestExplicitQuit()

        XCTAssertEqual(application.terminateCallCount, 1)
        XCTAssertEqual(coordinator.terminationReply(), .terminateNow)
    }

    func testLoginWindowEventsNeverPresentAndUserReopenPresentsOnce() {
        for event in [applicationEvent(id: kAEOpenApplication), applicationEvent(id: kAEReopenApplication)] {
            let intent = LaunchWindowAppleEventClassifier.event(
                for: event, senderBundleIdentifier: LaunchWindowAppleEventClassifier.loginWindowBundleIdentifier)
            XCTAssertEqual(intent, .loginItemLaunch)
            XCTAssertEqual(LaunchWindowPolicy.action(for: intent!, setupIsComplete: true), .none)
        }
        let explicitReopen = LaunchWindowAppleEventClassifier.event(
            for: applicationEvent(id: kAEReopenApplication), senderBundleIdentifier: "com.apple.finder")
        XCTAssertEqual(explicitReopen, .userReopen)
        XCTAssertEqual(
            LaunchWindowPolicy.action(for: explicitReopen!, setupIsComplete: true), .settings)
    }

    func testAppleEventDescriptorWithoutMarkerRemainsColdForNonLoginSender() {
        XCTAssertEqual(
            LaunchWindowAppleEventClassifier.event(
                for: applicationEvent(id: kAEOpenApplication), senderBundleIdentifier: "com.apple.Terminal"),
            .userColdOpen)
        XCTAssertEqual(
            LaunchWindowAppleEventClassifier.event(
                for: applicationEvent(id: kAEReopenApplication), senderBundleIdentifier: nil), .userReopen)
    }

    func testAppleEventRegistrationUsesOpenAndReopenHandlers() {
        let router = AppleEventRouterFake()
        let delegate = AppDelegate(appleEventRouter: router)

        delegate.applicationWillFinishLaunching(Notification(name: .init("test")))

        XCTAssertEqual(router.registrations.map(\.eventID), [
            AEEventID(kAEOpenApplication),
            AEEventID(kAEReopenApplication)
        ])
        XCTAssertEqual(router.registrations.map(\.eventClass), [AEEventClass(kCoreEventClass), AEEventClass(kCoreEventClass)])
        XCTAssertEqual(router.registrations.map(\.selector), [
            #selector(AppDelegate.handleOpenApplicationEvent(_:withReplyEvent:)),
            #selector(AppDelegate.handleReopenApplicationEvent(_:withReplyEvent:))
        ])
    }

    func testLoginItemIsSilentAndQueuedReopenPresentsAfterReadiness() {
        var coordinator = LaunchWindowCoordinator()
        let loginEvent = applicationEvent(id: kAEOpenApplication, loginItem: true)
        let reopenEvent = applicationEvent(id: kAEReopenApplication)

        let events: [(LaunchWindowEvent, NSAppleEventDescriptor)] = [(.loginItemLaunch, loginEvent), (.userReopen, reopenEvent)]
        for (intent, event) in events {
            let action = coordinator.action(for: intent, setupIsComplete: true,
                                            isReady: false, deliveryToken: .init(event: event))
            XCTAssertEqual(action, .none)
        }
        XCTAssertEqual(
            coordinator.drainPendingActions(setupIsComplete: true),
            [
                LaunchWindowPendingAction(event: .loginItemLaunch, action: .none),
                LaunchWindowPendingAction(event: .userReopen, action: .settings)
            ]
        )
    }

    func testColdOpenDeduplicatesSameDeliveryButAllowsLaterReopens() {
        var coordinator = LaunchWindowCoordinator()
        let coldOpen = applicationEvent(id: kAEOpenApplication)
        let reopen = applicationEvent(id: kAEReopenApplication)
        let laterReopen = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication), targetDescriptor: nil,
            returnID: 7, transactionID: 8)

        let deliveries: [(LaunchWindowEvent, NSAppleEventDescriptor, Bool, LaunchWindowAction)] = [
            (.userColdOpen, coldOpen, false, .setup),
            (.userColdOpen, coldOpen, false, .none),
            (.userReopen, reopen, true, .settings),
            (.userReopen, reopen, true, .none),
            (.userReopen, laterReopen, false, .setup),
            (.userReopen, laterReopen, true, .none)
        ]
        for (intent, event, complete, expected) in deliveries {
            let action = coordinator.action(for: intent, setupIsComplete: complete,
                                            deliveryToken: .init(event: event))
            XCTAssertEqual(action, expected, "return ID \(event.returnID) with setup complete \(complete)")
        }
    }

    func testUnknownAppleEventsProduceNoIntent() {
        let event = applicationEvent(id: kAEOpenDocuments, loginItem: true)

        XCTAssertNil(LaunchWindowAppleEventClassifier.event(for: event))
    }

    func testResourceLinksPointAtCuratedSources() {
        XCTAssertEqual(AirwaveResourceLinks.hrir.host, "airtable.com")
        XCTAssertTrue(AirwaveResourceLinks.hrir.path.hasPrefix("/embed/"))
        XCTAssertEqual(AirwaveResourceLinks.equalizer.absoluteString, "https://autoeq.app/")
    }

    func testConfigureOutputSurfaceHasOnlyTheTwoChannelPickersAndActions() throws {
        let view = try TestResources.source("ConfigureOutputView")
        let management = try TestResources.source("DeviceManagementView")
        let presentation = try TestResources.source("ConfigureOutputPopoverCoordinator")

        XCTAssertEqual(view.components(separatedBy: "Picker(title, selection:").count - 1, 1)
        XCTAssertEqual(view.components(separatedBy: "title: \"Left output\"").count - 1, 1)
        XCTAssertEqual(view.components(separatedBy: "title: \"Right output\"").count - 1, 1)
        XCTAssertTrue(view.contains("Left output"))
        XCTAssertTrue(view.contains("Right output"))
        XCTAssertTrue(view.contains("Button(\"Cancel\")"))
        XCTAssertTrue(view.contains("Button(\"Save\")"))
        XCTAssertTrue(view.contains("for \\(coordinator.deviceName)"))
        XCTAssertTrue(management.contains("Configure output…"))
        XCTAssertTrue(management.contains(".popover(isPresented:"))
        XCTAssertTrue(management.contains("ConfigureOutputPopoverCoordinator"))
        XCTAssertTrue(presentation.contains("savePresentedDraft"))
        XCTAssertTrue(presentation.contains("dismissTransiently"))
        XCTAssertFalse(management.contains("ConfigureOutputWindow"))
        XCTAssertFalse(view.contains("Advanced"))
        XCTAssertFalse(view.contains("Automatic"))
        XCTAssertFalse(view.localizedCaseInsensitiveContains("test tone"))
    }

    func testOnboardingHRIRDescriptionCanWrap() throws {
        let source = try TestResources.source("OnboardingView")
        XCTAssertTrue(source.contains(".frame(maxWidth: .infinity, alignment: .leading)"))
        XCTAssertTrue(source.contains(".fixedSize(horizontal: false, vertical: true)"))
        XCTAssertTrue(source.contains(".frame(height: 260, alignment: .top)"))
    }

    func testCapturePresentationUsesTruthfulStatesAndActions() {
        func presentation(_ access: CaptureAccessPresentation, status: AudioRuntimeState.Status, ready: Bool = false)
            -> OnboardingReadinessPresentation
        { .make(captureAccess: access, hasPreset: ready, runtimeStatus: status, isReady: ready) }

        XCTAssertEqual(presentation(.permissionRequired, status: .needsPermission).actionStep, .systemAudio)
        let unknown = presentation(.unverified, status: .inactive)
        XCTAssertFalse(unknown.isAttention)
        XCTAssertEqual(unknown.title, "Capture not confirmed")
        XCTAssertEqual(unknown.actionTitle, "Test System Audio Capture")

        let checking = presentation(.checking, status: .starting)
        XCTAssertFalse(checking.isAttention)
        XCTAssertNil(checking.actionStep)

        let reason = "Capture test timed out."
        let failed = presentation(.failed(reason: reason), status: .nativePassthrough(reason: reason))
        XCTAssertTrue(failed.isAttention)
        XCTAssertEqual(failed.actionTitle, "Review Capture")
        XCTAssertNil(presentation(.verified, status: .processing, ready: true).actionStep)
    }

    func testCaptureFailureGuidanceAppearsOnlyForFailedCaptureStates() {
        XCTAssertNil(CaptureFailureGuidance.make(for: .unverified))
        XCTAssertNil(CaptureFailureGuidance.make(for: .checking))
        XCTAssertNil(CaptureFailureGuidance.make(for: .verified))

        let permissionGuidance = CaptureFailureGuidance.make(for: .permissionRequired)
        XCTAssertNotNil(permissionGuidance)
        XCTAssertNil(permissionGuidance?.reason)
        XCTAssertEqual(permissionGuidance?.suggestions.count, 1)

        let failureGuidance = CaptureFailureGuidance.make(for: .failed(reason: "Capture test timed out."))
        XCTAssertEqual(failureGuidance?.reason, "Capture test timed out.")
        XCTAssertEqual(failureGuidance?.suggestions.count, 2)
        XCTAssertTrue(failureGuidance?.suggestions.contains("Enable Airwave under Privacy & Security → System Audio Capture.") == true)
        XCTAssertTrue(failureGuidance?.suggestions.contains("Use a physical output with a resolvable source feed; virtual and aggregate outputs are unsupported.") == true)
    }

    private func onboarding(_ status: AudioRuntimeState.Status, capture: AudioRuntimeState.CaptureAccess,
                            completed: Bool = false, connected: Bool = true) -> OnboardingViewModel {
        let persistence = PersistenceFake()
        persistence.isComplete = completed
        let runtime = AudioRuntimeState(status: status, currentOutput: connected ? output() : nil, captureAccess: capture)
        return OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)
    }

    func testCompletedSetupDoesNotRequireFreshCaptureWhenInactiveWithoutEffect() {
        let viewModel = onboarding(.inactive, capture: .unverified, completed: true, connected: false)
        XCTAssertFalse(viewModel.needsSetupAttention)
    }

    func testCompletedSetupUnknownCaptureDoesNotShowAttention() {
        let viewModel = onboarding(.starting, capture: .checking, completed: true, connected: false)
        XCTAssertFalse(viewModel.needsSetupAttention)
    }

    func testVerifiedCaptureCanCompleteWhileRuntimeIsNotYetSteadyState() {
        let viewModel = onboarding(.starting, capture: .verified)
        XCTAssertTrue(viewModel.canComplete(allowingUnknownCapture: false))
    }

    func testInitialSetupUnknownCaptureCannotCompleteButSubsequentSetupCan() {
        let viewModel = onboarding(.inactive, capture: .unverified)
        XCTAssertFalse(viewModel.canComplete(allowingUnknownCapture: false))
        XCTAssertTrue(viewModel.canComplete(allowingUnknownCapture: true))
    }

    func testCompleteUsesSetupEntryContext() {
        let persistence = PersistenceFake()
        let runtime = AudioRuntimeState(status: .inactive, currentOutput: output(), captureAccess: .unverified)
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        XCTAssertFalse(viewModel.complete(allowingUnknownCapture: false))
        XCTAssertFalse(persistence.isComplete)
        XCTAssertTrue(viewModel.complete(allowingUnknownCapture: true))
        XCTAssertTrue(persistence.isComplete)
    }

    func testSubsequentSetupCheckingCaptureCannotComplete() {
        let viewModel = onboarding(.starting, capture: .checking)
        XCTAssertFalse(viewModel.canComplete(allowingUnknownCapture: true))
    }

    func testKnownFailuresAndUnsupportedCaptureCannotCompleteInEitherSetupContext() {
        let persistence = PersistenceFake()

        for captureAccess in [AudioRuntimeState.CaptureAccess.permissionRequired, .failed(reason: "capture failed")] {
            let runtime = AudioRuntimeState(status: .processing, currentOutput: output(), captureAccess: captureAccess)
            let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

            XCTAssertFalse(viewModel.canComplete(allowingUnknownCapture: false), "Unexpectedly allowed initial completion for \(captureAccess)")
            XCTAssertFalse(viewModel.canComplete(allowingUnknownCapture: true), "Unexpectedly allowed subsequent completion for \(captureAccess)")
        }

        let unsupportedRuntime = AudioRuntimeState(
            status: .processing, currentOutput: output(channels: 1), captureAccess: .verified)
        let unsupportedViewModel = OnboardingViewModel(
            runtime: unsupportedRuntime, actions: ActionsFake(), persistence: persistence)

        XCTAssertFalse(unsupportedViewModel.canComplete(allowingUnknownCapture: false))
        XCTAssertFalse(unsupportedViewModel.canComplete(allowingUnknownCapture: true))
    }

    func testLiveHealthIssueBlocksSubsequentUnknownCaptureCompletion() {
        let persistence = PersistenceFake()
        let runtime = AudioRuntimeState(
            status: .inactive, currentOutput: output(), captureAccess: .unverified,
            healthIssues: [.captureTestFailed(reason: "current timeout")])
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        XCTAssertFalse(viewModel.canComplete(allowingUnknownCapture: true))
    }

    func testCaptureRequestDelegatesToRuntimeAndFocusRestores() {
        let actions = ActionsFake()
        let focus = FocusFake()
        let viewModel = OnboardingViewModel(
            runtime: AudioRuntimeState(), actions: actions, persistence: PersistenceFake(), focusRestorer: focus)

        viewModel.requestPermission()
        XCTAssertEqual(actions.requestCount, 1)
        XCTAssertEqual(focus.beginCount, 1)
    }

    func testCaptureFailureGuidanceActionsDelegateToExistingActions() {
        let actions = ActionsFake()
        let viewModel = OnboardingViewModel(
            runtime: AudioRuntimeState(captureAccess: .failed(reason: "silent")), actions: actions,
            persistence: PersistenceFake())

        viewModel.openPermissionSettings()
        viewModel.requestPermission()

        XCTAssertEqual(actions.settingsCount, 1)
        XCTAssertEqual(actions.requestCount, 1)
    }

    func testCaptureFailureGuidanceTracksOnlyLiveCaptureState() {
        let runtime = AudioRuntimeState(captureAccess: .failed(reason: "first failure"))
        let persistence = PersistenceFake()
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        XCTAssertEqual(viewModel.captureFailureGuidance?.reason, "first failure")

        runtime.setCaptureAccess(.unverified)
        XCTAssertNil(viewModel.captureFailureGuidance)
        XCTAssertEqual(viewModel.captureAccessPresentation, .unverified)
        runtime.setCaptureAccess(.checking)
        XCTAssertNil(viewModel.captureFailureGuidance)
        XCTAssertEqual(viewModel.captureAccessPresentation, .checking)

        runtime.setCaptureAccess(.failed(reason: "second failure"))
        XCTAssertEqual(viewModel.captureFailureGuidance?.reason, "second failure")

        runtime.setCaptureAccess(.verified)
        XCTAssertNil(viewModel.captureFailureGuidance)
        XCTAssertEqual(viewModel.captureAccessPresentation, .verified)
    }

    func testStartingForcedTestClearsPreviousGuidance() {
        let runtime = AudioRuntimeState(captureAccess: .failed(reason: "previous timeout"))
        let persistence = PersistenceFake()
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        runtime.setCaptureAccess(.checking)
        XCTAssertNil(viewModel.captureFailureGuidance)

        runtime.setCaptureAccess(.verified)

        XCTAssertNil(viewModel.captureFailureGuidance)
    }

    func testLegacyPersistedCaptureFailureIsRemovedWithoutResettingCompletion() throws {
        let suite = "Airwave.ProductSetupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(UserDefaultsOnboardingPersistenceV2.currentVersion, forKey: "Airwave.OnboardingV2.Version")
        defaults.set(true, forKey: "Airwave.OnboardingV2.Completed")
        defaults.set(Data("legacy failure".utf8), forKey: "Airwave.OnboardingV2.CaptureFailure")

        let persistence = UserDefaultsOnboardingPersistenceV2(defaults: defaults)

        XCTAssertTrue(persistence.isComplete)
        XCTAssertNil(defaults.object(forKey: "Airwave.OnboardingV2.CaptureFailure"))
    }

    func testUnknownCaptureWithoutPersistedFailureRemainsUnverifiedPresentation() {
        let runtime = AudioRuntimeState(captureAccess: .unverified)
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: PersistenceFake())

        XCTAssertEqual(viewModel.captureAccessPresentation, .unverified)
    }

    func testCurrentHealthIssueShowsAttentionAndRoutesCompletedSetupToHealth() {
        let persistence = PersistenceFake()
        persistence.isComplete = true
        let runtime = AudioRuntimeState(
            currentOutput: output(), captureAccess: .verified,
            healthIssues: [.equalizerFailed(reason: "invalid filter")])

        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        XCTAssertTrue(viewModel.needsSetupAttention)
        XCTAssertEqual(viewModel.recommendedVoluntaryEntryStep, .liveHealth)
        XCTAssertEqual(RuntimeHealthIssuePresentation.make(for: runtime.healthIssues[0]).action, .openEqualizer)
    }

    func testEveryHealthIssueHasCategorySpecificRecoveryPresentation() {
        let cases: [(RuntimeHealthIssue, RuntimeHealthRecoveryAction)] = [
            (.permissionRequired, .reviewCapture), (.captureTestFailed(reason: "timeout"), .reviewCapture),
            (.noUsableOutput, .retry), (.unsupportedOutput(reason: "virtual"), .retry),
            (.invalidOutputRouting(reason: "channels unavailable"), .retry),
            (.audioPipelineFailed(reason: "format"), .retry),
            (.resourceRecovery(reason: "cleanup"), .retry),
            (.spatialPresetFailed(reason: "HRIR"), .chooseHRIR),
            (.equalizerFailed(reason: "filter"), .openEqualizer)
        ]

        for (issue, expectedAction) in cases {
            let presentation = RuntimeHealthIssuePresentation.make(for: issue)
            XCTAssertEqual(presentation.action, expectedAction)
            XCTAssertFalse(presentation.title.isEmpty)
            XCTAssertFalse(presentation.detail.isEmpty)
            XCTAssertFalse(presentation.suggestions.isEmpty)
        }
    }

    func testFirstRunDefaultsEnableLaunchAtLoginAndHideMenuBarItem() throws {
        let suite = "Airwave.ProductSetupDefaultsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let loginItem = LoginItemAdapterFake()
        let launchAtLogin = LaunchAtLoginManager(adapter: loginItem)
        let migrated = try SettingsSchemaV2Migrator(defaults: defaults, launchAtLogin: launchAtLogin).migrateIfNeeded()
        let menuVisibility = MenuBarVisibilityManager(defaults: defaults, visibilityDidChange: {})

        XCTAssertTrue(migrated)
        XCTAssertTrue(launchAtLogin.isEnabled)
        XCTAssertEqual(loginItem.registerCount, 1)
        XCTAssertFalse(menuVisibility.isVisible)
    }

    func testExistingMenuBarPreferenceIsPreserved() throws {
        let suite = "Airwave.ProductSetupDefaultsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: MenuBarVisibilityManager.defaultsKey)

        let menuVisibility = MenuBarVisibilityManager(defaults: defaults, visibilityDidChange: {})

        XCTAssertTrue(menuVisibility.isVisible)
    }

    private func output(channels: Int = 2) -> OutputDeviceDescriptor {
        profileDevice(id: 1, uid: "built-in", name: "Built-in Output", transport: "Built-in", channels: channels)
    }

    // MARK: Multichannel support routing

    func testVoluntaryEntryUsesSharedSupportResultForStereo() {
        let persistence = PersistenceFake()
        let runtime = AudioRuntimeState(
            status: .inactive, currentOutput: device(channels: 2), captureAccess: .unverified)
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        XCTAssertTrue(runtime.currentOutput?.isSupportedProfileOutput == true)
        XCTAssertEqual(viewModel.recommendedVoluntaryEntryStep, .systemAudio)
    }

    func testVoluntaryEntryTreatsResolvedMultichannelAsSupported() {
        // Unlabeled 6ch resolves via the shared plan-038 rule; width alone must not route to health.
        let persistence = PersistenceFake()
        let runtime = AudioRuntimeState(
            status: .inactive, currentOutput: device(channels: 6), captureAccess: .unverified)
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        XCTAssertTrue(runtime.currentOutput?.isSupportedProfileOutput == true)
        XCTAssertEqual(viewModel.recommendedVoluntaryEntryStep, .systemAudio)
    }

    func testVoluntaryEntryAcceptsDuplicateStereoInterfaceAsRoutable() {
        let persistence = PersistenceFake()
        let runtime = AudioRuntimeState(
            status: .inactive, currentOutput: device(channels: 4, labels: [1, 2, 1, 2]), captureAccess: .unverified)
        let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

        XCTAssertFalse(runtime.currentOutput?.isSupportedProfileOutput == true)
        XCTAssertTrue(runtime.isCurrentOutputRoutable)
        XCTAssertEqual(viewModel.recommendedVoluntaryEntryStep, .systemAudio)
    }

    func testVoluntaryEntryRoutesMultiStreamVirtualAggregateAndNarrowToHealth() {
        for currentOutput in [
            device(channels: 2, streams: 2),
            device(channels: 2, virtual: true),
            device(channels: 2, aggregate: true),
            device(channels: 1)
        ] {
            let persistence = PersistenceFake()
            let runtime = AudioRuntimeState(status: .inactive, currentOutput: currentOutput, captureAccess: .unverified)
            let viewModel = OnboardingViewModel(runtime: runtime, actions: ActionsFake(), persistence: persistence)

            XCTAssertFalse(currentOutput.isSupportedProfileOutput)
            XCTAssertEqual(viewModel.recommendedVoluntaryEntryStep, .liveHealth)
        }
    }

    func testVoluntaryEntryKeepsPermissionAndSetupOrdering() {
        // Capture failure outranks even an unsupported output; permission status does too.
        let failedRuntime = AudioRuntimeState(
            status: .inactive, currentOutput: device(channels: 4, labels: [1, 2, 1, 2]),
            captureAccess: .failed(reason: "capture failed"))
        XCTAssertEqual(
            OnboardingViewModel(runtime: failedRuntime, actions: ActionsFake(), persistence: PersistenceFake())
                .recommendedVoluntaryEntryStep, .systemAudio)
        let permissionRuntime = AudioRuntimeState(
            status: .needsPermission, currentOutput: device(channels: 4, labels: [1, 2, 1, 2]),
            captureAccess: .unverified)
        XCTAssertEqual(
            OnboardingViewModel(runtime: permissionRuntime, actions: ActionsFake(), persistence: PersistenceFake())
                .recommendedVoluntaryEntryStep, .systemAudio)
    }

    func testResolvedMultichannelCanCompleteWhileUnresolvedCannot() {
        let persistence = PersistenceFake()
        let supported = AudioRuntimeState(
            status: .processing, currentOutput: device(channels: 8), captureAccess: .verified)
        XCTAssertTrue(
            OnboardingViewModel(runtime: supported, actions: ActionsFake(), persistence: persistence).canComplete(
                allowingUnknownCapture: false))
        let unresolved = AudioRuntimeState(
            status: .processing, currentOutput: device(channels: 3, labels: [1, 2, 99]), captureAccess: .verified)
        XCTAssertFalse(
            OnboardingViewModel(runtime: unresolved, actions: ActionsFake(), persistence: persistence).canComplete(
                allowingUnknownCapture: false))
        XCTAssertFalse(
            OnboardingViewModel(runtime: unresolved, actions: ActionsFake(), persistence: persistence).canComplete(
                allowingUnknownCapture: true))
    }

    func testUnsupportedOutputPresentationDescribesSourceResolution() {
        let presentation = RuntimeHealthIssuePresentation.make(for: .unsupportedOutput(reason: "custom reason"))

        XCTAssertEqual(presentation.detail, "custom reason")
        XCTAssertEqual(presentation.action, .retry)
        XCTAssertTrue(presentation.suggestions.contains(where: {
            $0.contains("physical output") && $0.contains("resolvable stereo or surround source feed")
        }))
    }

    func testRoutingOnlyStatusIsPresentedAsActiveAudio() {
        let presentation = RuntimeMenuPresentation.make(from: .routing)

        XCTAssertEqual(presentation.healthTitle, "Routing audio")
        XCTAssertEqual(presentation.statusIconName, "waveform.circle.fill")
        XCTAssertTrue(presentation.healthDetail.contains("selected output channels"))
        XCTAssertFalse(presentation.canRetry)
    }

    func testInvalidSavedOutputRouteHasRepairGuidance() {
        let presentation = RuntimeHealthIssuePresentation.make(
            for: .invalidOutputRouting(reason: "Choose two distinct output channels available on this device."))

        XCTAssertEqual(presentation.title, "Output routing needs repair")
        XCTAssertTrue(presentation.detail.contains("distinct output channels"))
        XCTAssertEqual(presentation.action, .retry)
    }

    func testNoUsableOutputPresentationAvoidsStereoOnlyWording() {
        let presentation = RuntimeHealthIssuePresentation.make(for: .noUsableOutput)

        XCTAssertEqual(presentation.action, .retry)
        XCTAssertFalse(presentation.detail.contains("stereo"))
        XCTAssertFalse(presentation.suggestions.joined(separator: " ").contains("stereo"))
    }

    private func device(
        channels: Int, labels: [UInt32]? = nil, streams: Int = 1, virtual: Bool = false, aggregate: Bool = false
    ) -> OutputDeviceDescriptor {
        profileDevice(id: 99, uid: "plan043-device", name: "Plan 043 Device", transport: "HDMI", virtual: virtual,
                      aggregate: aggregate, channels: channels, streamCount: streams, channelLabels: labels)
    }
}

private func applicationEvent(id: AEEventID, loginItem: Bool = false) -> NSAppleEventDescriptor {
    let event = NSAppleEventDescriptor(
        eventClass: AEEventClass(kCoreEventClass), eventID: id, targetDescriptor: nil,
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    if loginItem {
        event.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: AEKeyword(keyAELaunchedAsLogInItem))
    }
    return event
}

@MainActor
private final class AppleEventRouterFake: ApplicationAppleEventRouting {
    struct Registration {
        let selector: Selector
        let eventClass: AEEventClass
        let eventID: AEEventID
    }

    private(set) var registrations: [Registration] = []

    func register(target: NSObject, selector: Selector, eventClass: AEEventClass, eventID: AEEventID) {
        registrations.append(Registration(selector: selector, eventClass: eventClass, eventID: eventID))
    }

    func remove(eventClass: AEEventClass, eventID: AEEventID) {}
}

@MainActor
private final class ApplicationLifecycleApplicationFake: ApplicationLifecycleApplication {
    var windows: [NSWindow] = []
    var states: [ObjectIdentifier: ApplicationLifecycleCoordinator.FocusWindowState] = [:]
    private(set) var terminateCallCount = 0

    @discardableResult
    func setActivationPolicy(_ activationPolicy: NSApplication.ActivationPolicy) -> Bool { true }

    func terminate(_ sender: Any?) { terminateCallCount += 1 }
}

@MainActor
private final class AppleEventSenderResolverFake: AppleEventSenderResolving {
    var bundleIdentifier: String?
    private(set) var resolutionCount = 0

    init(bundleIdentifier: String?) { self.bundleIdentifier = bundleIdentifier }

    func bundleIdentifier(for event: NSAppleEventDescriptor) -> String? {
        resolutionCount += 1
        return bundleIdentifier
    }
}

@MainActor
private final class LoginItemAdapterFake: LoginItemAdapting {
    var isEnabled = false
    var registerCount = 0

    func register() throws {
        registerCount += 1
        isEnabled = true
    }

    func unregister() throws { isEnabled = false }
}

@MainActor
private final class ActionsFake: AudioRuntimeUserActions {
    var requestCount = 0
    var settingsCount = 0
    func requestSystemAudioAccess() { requestCount += 1 }
    func retryNow() {}
    func openSystemAudioRecordingSettings() { settingsCount += 1 }
}

@MainActor
private final class FocusFake: PermissionFocusRestoring {
    var beginCount = 0
    func beginPermissionRequest() { beginCount += 1 }
    func permissionRequestResolved() {}
}

private final class PersistenceFake: OnboardingPersisting {
    var version = 2
    var checkpoint: OnboardingStepV2 = .welcome
    var isComplete = false
    var isDeferred = false
}
