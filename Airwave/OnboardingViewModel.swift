import AppKit
import Combine

struct CaptureFailureGuidance: Equatable {
    let reason: String?
    let suggestions: [String]

    static func make(for captureAccess: AudioRuntimeState.CaptureAccess) -> Self? {
        switch captureAccess {
        case .permissionRequired:
            return Self(
                reason: nil,
                suggestions: [
                    "Enable Airwave under Privacy & Security → System Audio Capture."
                ]
            )
        case .failed(let reason):
            return Self(
                reason: reason,
                suggestions: [
                    "Enable Airwave under Privacy & Security → System Audio Capture.",
                    "Use a physical output with a resolvable source feed; virtual and aggregate outputs are unsupported."
                ]
            )
        case .unverified, .checking, .verified:
            return nil
        }
    }
}

enum OnboardingPresentationContext {
    case automaticFirstSetup
    case voluntary
}

@MainActor
final class OnboardingViewModel: ObservableObject {
    static let shared = OnboardingViewModel(runtime: .shared)
    @Published private(set) var currentStep: OnboardingStepV2
    let runtime: AudioRuntimeState
    private let persistence: UserDefaultsOnboardingPersistenceV2
    private weak var requestingWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    init(runtime: AudioRuntimeState, defaults: UserDefaults = .standard) {
        self.runtime = runtime
        persistence = UserDefaultsOnboardingPersistenceV2(defaults: defaults)
        currentStep = persistence.checkpoint
        runtime.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        runtime.$captureAccess.sink { [weak self] access in
            guard let self, access != .checking, let window = self.requestingWindow else { return }
            self.requestingWindow = nil
            guard window.isVisible else { return }
            AppDelegate.windows.apply(.regular)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            window.takeFocus()
        }.store(in: &cancellables)
    }

    var captureFailureGuidance: CaptureFailureGuidance? { .make(for: runtime.captureAccess) }
    var isComplete: Bool { persistence.isComplete }
    var needsSetupAttention: Bool { !isComplete || runtime.hasBlockingHealthIssue }

    var recommendedVoluntaryEntryStep: OnboardingStepV2 {
        if persistence.isComplete && runtime.hasBlockingHealthIssue { return .liveHealth }
        if persistence.isComplete { return .welcome }
        if runtime.status == .needsPermission { return .systemAudio }
        if case .failed = runtime.captureAccess { return .systemAudio }
        if runtime.currentOutput != nil, !runtime.isCurrentOutputRoutable {
            return .liveHealth
        }
        if runtime.captureAccess != .verified { return .systemAudio }
        return .liveHealth
    }

    func canComplete(allowingUnknownCapture: Bool) -> Bool {
        guard runtime.isCurrentOutputRoutable else { return false }
        guard !runtime.hasBlockingHealthIssue else { return false }

        switch runtime.captureAccess {
        case .verified:
            return true
        case .unverified:
            return allowingUnknownCapture
        case .checking, .permissionRequired, .failed:
            return false
        }
    }

    func move(by offset: Int) {
        let index = currentStep.index + offset
        guard OnboardingStepV2.allCases.indices.contains(index) else { return }
        selectStep(OnboardingStepV2.allCases[index])
    }

    func selectStep(_ step: OnboardingStepV2) {
        currentStep = step
        persistence.checkpoint = step
    }

    func requestPermission() {
        requestingWindow = NSApp.keyWindow ?? NSApp.windows.first {
            $0.identifier == SettingsWindowPresenter.windowIdentifier && $0.isVisible
        }
        AudioRuntimeController.shared.requestSystemAudioAccess()
    }

    func openPermissionSettings() { AudioRuntimeController.shared.openSystemAudioRecordingSettings() }
    func retry() { AudioRuntimeController.shared.retryNow() }

    func prepareForPresentation(_ context: OnboardingPresentationContext) {
        persistence.clearDeferral()
        selectStep(context == .automaticFirstSetup ? .welcome : recommendedVoluntaryEntryStep)
    }

    @discardableResult
    func complete(allowingUnknownCapture: Bool) -> Bool {
        guard canComplete(allowingUnknownCapture: allowingUnknownCapture) else { return false }
        persistence.isComplete = true
        persistence.clearDeferral()
        persistence.checkpoint = .liveHealth
        return true
    }
}
