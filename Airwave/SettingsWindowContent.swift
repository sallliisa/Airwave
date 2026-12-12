import AppKit
import SwiftUI

struct SettingsWindowContent: View {
    @ObservedObject var state: SettingsWindowContentState
    @ObservedObject private var onboarding = OnboardingViewModel.shared
    @ObservedObject private var profiles = DeviceProfileManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isQuitConfirmationPresented = false

    private var modeTransition: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : AirwaveMotion.pageTransition
    }

    var body: some View {
        ZStack {
            AirwavePalette.canvas.ignoresSafeArea()
            pageContent

            VStack(spacing: 0) {
                AirwaveTopBar {
                    topBarCenter
                } trailing: {
                    topBarTrailing
                }
                .animation(
                    reduceMotion ? nil : AirwaveMotion.pageTransition,
                    value: state.settingsPage
                )
                Spacer(minLength: 0)
            }
        }
        .frame(width: SettingsWindowPresenter.contentSize.width, height: SettingsWindowPresenter.contentSize.height)
        .animation(modeTransition, value: state.mode)
        .animation(modeTransition, value: state.canReturnToSettings)
        .preferredColorScheme(.dark)
        .clipped()
        .confirmationDialog(
            "Quit Airwave?",
            isPresented: $isQuitConfirmationPresented
        ) {
            Button("Quit Airwave", role: .destructive) {
                ApplicationLifecycleCoordinator.shared.requestExplicitQuit()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Audio processing will stop and Airwave will quit.")
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch state.mode {
        case .setup:
            OnboardingView(
                viewModel: onboarding,
                canReturnToSettings: state.canReturnToSettings,
                onReturnToSettings: { state.show(.settings) },
                onOpenEqualizerSettings: {
                    state.show(.settings)
                    state.selectSettingsPage(.equalizer)
                }
            )
            .transition(pageRevealTransition)
        case .settings:
            SettingsView(state: state)
                .transition(pageRevealTransition)
        }
    }

    private var pageRevealTransition: AnyTransition {
        reduceMotion ? .opacity : .airwaveBlurScaleReveal
    }

    @ViewBuilder
    private var topBarCenter: some View {
        switch state.mode {
        case .setup:
            OnboardingProgressIndicator(model: onboarding)
        case .settings:
            if state.settingsPage == .general || state.settingsPage == .equalizer {
                deviceMenu
            }
        }
    }

    private var deviceMenu: some View {
        Group {
            if let editing = profiles.editingTarget {
                Menu {
                    ForEach(profiles.targets) { target in
                        Button {
                            profiles.selectEditingDevice(uid: target.deviceUID)
                        } label: {
                            HStack {
                                if target.deviceUID == profiles.editingDeviceUID { Image(systemName: "checkmark") }
                                Text(target.deviceName)
                                if target.isCurrent { Text("Current") }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(editing.deviceName)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .frame(minWidth: AirwaveLayout.topBarControlMinSize, minHeight: AirwaveLayout.topBarControlMinSize)
                    .contentShape(Rectangle())
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Editing audio device")
                .accessibilityValue(editing.deviceName)
            } else {
                Text("No Supported Output").foregroundStyle(.secondary)
                    .accessibilityLabel("No supported output device")
            }
        }
    }

    @ViewBuilder
    private var topBarTrailing: some View {
        switch state.mode {
        case .setup:
            Text("Page \(onboarding.currentStep.pageNumber) of \(OnboardingStepV2.allCases.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        case .settings:
            Button {
                isQuitConfirmationPresented = true
            } label: {
                Image(systemName: "power")
                    .frame(width: AirwaveLayout.topBarControlMinSize, height: AirwaveLayout.topBarControlMinSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.red)
            .accessibilityLabel("Quit Airwave and stop processing")
            .help("Quit Airwave and stop audio processing")
        }
    }
}
