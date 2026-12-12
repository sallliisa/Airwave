import SwiftUI

struct OnboardingView: View {
    @ObservedObject var viewModel: OnboardingViewModel
    var canReturnToSettings = false
    var onReturnToSettings: () -> Void = {}
    var onOpenEqualizerSettings: () -> Void = {}
    @ObservedObject private var runtime = AudioRuntimeState.shared
    @ObservedObject private var profiles = DeviceProfileManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            AirwavePageLayout(mode: .compact, page: viewModel.currentStep) {
                stepHeader
                stepBody
            }
            AirwaveScrollEdgeFades()
        }
        .overlay(alignment: .bottom) { footer.padding(.horizontal, 24).padding(.bottom, 24) }
    }

    private var pageAnimation: Animation { AirwaveMotion.onboarding(reduceMotion) }

    private func navigate(to step: OnboardingStepV2) {
        guard step != viewModel.currentStep else { return }
        withAnimation(pageAnimation) { viewModel.selectStep(step) }
    }

    private var stepHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(currentStepTitle).font(.largeTitle.weight(.semibold))
            Text(stepProgressLabel).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var currentStepTitle: String {
        if viewModel.currentStep == .liveHealth, runtime.hasBlockingHealthIssue { return "Airwave needs attention" }
        if viewModel.currentStep == .liveHealth { return readinessPresentation.title }
        return viewModel.currentStep.title
    }

    private var stepProgressLabel: String {
        switch viewModel.currentStep {
        case .welcome: "Before you begin"
        case .liveHealth:
            runtime.hasBlockingHealthIssue
                ? "Health & Troubleshooting"
                : (runtime.isSetupHealthy ? "All is set. Airwave is now set up." : "Finish setup to use Airwave.")
        default: "Step \(viewModel.currentStep.pageNumber - 1) of 2"
        }
    }

    @ViewBuilder
    private var stepBody: some View {
        switch viewModel.currentStep {
        case .welcome: welcomeStep
        case .systemAudio: systemAudioStep
        case .hrirPreset: hrirStep
        case .liveHealth:
            ScrollView {
                liveHealthStep
                    .padding(.bottom, 88)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: AirwaveLayout.sectionContentSpacing) {
            Text("Set up Airwave for spatial audio.").font(.title3)
            Text("Airwave processes sound from your Mac and creates a spacious listening experience. Setup only takes a moment.")
                .foregroundStyle(.secondary)

            VStack(spacing: AirwaveLayout.cardSpacing) {
                infoCard(
                    "Allow system audio capture",
                    systemImage: "waveform.badge.mic",
                    text: "Airwave requires permission to capture system audio so it can apply spatial processing to sound from your Mac."
                )
                infoCard(
                    "Use stereo headphones",
                    systemImage: "headphones",
                    text: "HRIR works best with stereo headphones. Speakers and other outputs may not produce the intended spatial effect."
                )
            }
        }
    }

    private var systemAudioStep: some View {
        VStack(alignment: .leading, spacing: AirwaveLayout.sectionContentSpacing) {
            Text("Allow Airwave to capture system audio so it can apply the selected HRIR preset. Airwave does not use microphone access.")
            captureAccessCard
            if let guidance = viewModel.captureFailureGuidance {
                captureFailureGuidance(guidance)
            }
            captureTestControls
        }
    }

    @ViewBuilder
    private var captureTestControls: some View {
        HStack {
            switch viewModel.captureAccessPresentation {
            case .checking:
                ProgressView().controlSize(.small)
                Text("Playing a short test sound…").font(.callout).foregroundStyle(.secondary)
            case .unverified:
                if viewModel.captureFailureGuidance == nil {
                    Button("Test System Audio Capture") { viewModel.requestPermission() }
                        .buttonStyle(.borderedProminent)
                }
            case .verified:
                Button("Test Again") { viewModel.requestPermission() }
                    .buttonStyle(.borderedProminent)
            case .permissionRequired, .failed:
                EmptyView()
            }
        }
    }

    private func captureFailureGuidance(_ guidance: CaptureFailureGuidance) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Try these fixes")
                .font(.system(size: 13, weight: .medium))

            if let reason = guidance.reason {
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(guidance.suggestions, id: \.self) { suggestion in
                    suggestionRow(suggestion)
                }
            }

            HStack(spacing: 14) {
                Button("Open System Settings") { viewModel.openPermissionSettings() }
                    .buttonStyle(.link)
                Button("Test Again") { viewModel.requestPermission() }
                    .buttonStyle(.link)
            }
        }
        .padding(AirwaveLayout.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .airwaveCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Capture troubleshooting suggestions")
    }

    private var hrirStep: some View {
        VStack(alignment: .leading, spacing: AirwaveLayout.sectionContentSpacing) {
            Text("Choose the HRIR preset used by Airwave for processing. You can play audio in the background to audition it in real time")
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            AirwaveHRIRPicker(target: .current)
            .frame(height: 260, alignment: .top)
            .disabled(profiles.currentDeviceUID == nil)
            .airwaveCard()
        }
    }

    private var liveHealthStep: some View {
        let presentation = readinessPresentation
        return VStack(alignment: .leading, spacing: AirwaveLayout.sectionSpacing) {
            if runtime.healthIssues.isEmpty {
                statusCard(
                    icon: runtime.isSetupHealthy
                        ? "checkmark.seal.fill"
                        : (presentation.isAttention ? "exclamationmark.triangle.fill" : "info.circle.fill"),
                    color: runtime.isSetupHealthy ? .green : (presentation.isAttention ? .orange : .secondary),
                    title: presentation.title,
                    detail: presentation.detail
                )

                if let actionStep = presentation.actionStep {
                    Button(presentation.actionTitle ?? (actionStep == .systemAudio ? "Review Capture" : "Choose a Preset")) {
                        navigate(to: actionStep)
                    }
                    .buttonStyle(.borderedProminent)
                }

                if presentation.canRetry {
                    Button("Retry") { viewModel.retry() }.buttonStyle(.borderedProminent)
                }
            } else {
                ForEach(Array(runtime.healthIssues.enumerated()), id: \.offset) { _, issue in
                    healthIssueCard(RuntimeHealthIssuePresentation.make(for: issue))
                }
            }

            VStack(alignment: .leading, spacing: AirwaveLayout.sectionContentSpacing) {
                AirwaveSectionHeader(
                    title: "Application",
                    subtitle: "Choose whether Airwave starts automatically."
                )

                AirwavePreferences(onboarding: true).airwaveCard()
            }
        }
    }

    private func healthIssueCard(_ presentation: RuntimeHealthIssuePresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(presentation.title, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.orange)
            Text(presentation.detail).font(.callout).foregroundStyle(.secondary)
            ForEach(presentation.suggestions, id: \.self) { suggestion in
                suggestionRow(suggestion)
            }
            Button(presentation.actionTitle) { perform(presentation.action) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(AirwaveLayout.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .airwaveCard(.orange.opacity(0.09))
    }

    private func suggestionRow(_ suggestion: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text("•")
            Text(suggestion)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func perform(_ action: RuntimeHealthRecoveryAction) {
        switch action {
        case .reviewCapture: navigate(to: .systemAudio)
        case .retry: viewModel.retry()
        case .chooseHRIR: navigate(to: .hrirPreset)
        case .openEqualizer: onOpenEqualizerSettings()
        }
    }

    private var footer: some View {
        let isCompletion = viewModel.currentStep == .liveHealth
        let primaryLabel = isCompletion
            ? (profiles.currentProfile?.hrirPresetID == nil ? "Finish Setup" : "Start Airwave")
            : (viewModel.currentStep == .welcome ? "Begin Setup" : "Continue")

        return HStack {
            if canReturnToSettings {
                Button(action: onReturnToSettings) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Back to Settings")
                    }
                }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            AirwaveIconButton(systemImage: "chevron.left", accessibilityLabel: "Back",
                              isEnabled: viewModel.currentStep != .welcome) {
                withAnimation(pageAnimation) { viewModel.goBack() }
            }

            AirwaveIconButton(
                systemImage: isCompletion ? "play.fill" : "arrow.right",
                accessibilityLabel: primaryLabel, isProminent: true,
                isEnabled: !isCompletion || viewModel.canComplete(allowingUnknownCapture: canReturnToSettings)
            ) {
                if isCompletion {
                    if viewModel.complete(allowingUnknownCapture: canReturnToSettings) { onReturnToSettings() }
                } else {
                    withAnimation(pageAnimation) { viewModel.advance() }
                }
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    private var captureAccessCard: some View {
        let status: (icon: String, color: Color, detail: String) = switch viewModel.captureAccessPresentation {
        case .unverified: ("circle", .secondary, "Airwave will play a short sound and listen for captured system audio.")
        case .checking: ("hourglass", .secondary, "A short test sound may play while Airwave verifies captured PCM.")
        case .verified: ("checkmark.seal.fill", .green, "Airwave successfully captured system audio.")
        case .permissionRequired: ("exclamationmark.triangle.fill", .orange, "Enable Airwave in Privacy & Security, then test again.")
        case .failed(let reason): ("exclamationmark.triangle.fill", .orange, reason)
        }
        return statusCard(icon: status.icon, color: status.color, title: "System Audio Capture", detail: status.detail)
    }

    private var readinessPresentation: OnboardingReadinessPresentation {
        OnboardingReadinessPresentation.make(
            captureAccess: viewModel.captureAccessPresentation,
            hasPreset: profiles.currentProfile?.hrirPresetID != nil,
            runtimeStatus: runtime.status,
            isReady: runtime.isSetupHealthy,
            hasCaptureFailureGuidance: viewModel.captureFailureGuidance != nil
        )
    }

    private func statusCard(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(color).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(color)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(AirwaveLayout.cardPadding)
        .airwaveCard(color.opacity(0.09))
    }

    private func infoCard(_ title: String, systemImage: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage).foregroundStyle(.primary).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(AirwaveLayout.cardPadding)
        .airwaveCard()
    }

}
