import SwiftUI

private extension SettingsPage {
    var subtitle: String {
        switch self {
        case .general: "Choose your spatial profile and application preferences."
        case .equalizer: "Import and choose an EqualizerAPO-format preset."
        case .devices: "Configure stereo output channels or manage device profiles."
        case .application: "Manage startup, updates, and app information."
        }
    }
}

struct SettingsView: View {
    @ObservedObject var state: SettingsWindowContentState
    @ObservedObject private var onboarding = OnboardingViewModel.shared
    @EnvironmentObject private var viewModel: MenuBarViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var page: SettingsPage { state.settingsPage }

    var body: some View {
        AirwavePageLayout(mode: page == .general ? .fullScreen : .compact, page: page) {
            pageHeader
            VStack(alignment: .leading, spacing: AirwaveLayout.sectionSpacing) {
                settingsPageContent.frame(maxWidth: .infinity, alignment: .topLeading)
                #if DEBUG
                if page == .general { SettingsDebugHealthSection() }
                #endif
            }
        }
        .animation(reduceMotion ? nil : AirwaveMotion.pageTransition, value: page)
    }

    private var pageHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 14) {
                if page != .general {
                    AirwaveIconButton(systemImage: "chevron.left", accessibilityLabel: "Back to Settings") {
                        state.selectSettingsPage(.general)
                    }
                }
                Text(page == .general ? "Settings" : page.title).font(.largeTitle.weight(.semibold))
                if page == .general, onboarding.needsSetupAttention {
                    Label(onboarding.isComplete ? "Airwave needs attention" : "Complete setup",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
            Text(page.subtitle).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var settingsPageContent: some View {
        switch page {
        case .general:
            AirwaveEqualHeightColumnsLayout(spacing: AirwaveLayout.cardSpacing) {
                VStack(alignment: .leading, spacing: 0) {
                    AirwaveSectionHeader(title: "Spatial Profile", subtitle: "Choose the HRIR preset Airwave uses for spatial audio.")
                        .padding(AirwaveLayout.cardPadding)
                    Divider()
                    AirwaveHRIRPicker(target: .editing).frame(minHeight: 300, maxHeight: .infinity)
                }
                .airwaveCard()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                navigation.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        case .equalizer: EqualizerSettingsView()
        case .devices: DeviceManagementView()
        case .application:
            VStack(spacing: 0) {
                AirwavePreferences()
                Divider().padding(.leading, 30)
                SoftwareUpdateRow()
                Divider().padding(.leading, 30)
                AirwaveSettingsRow(icon: "info.circle.fill", title: "About Airwave", subtitle: "Version and app information") {
                    Button("About…", action: viewModel.showAbout).airwaveActionButton()
                }
            }
            .airwaveCard()
        }
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: AirwaveLayout.sectionContentSpacing) {
            AirwaveSectionHeader(title: "Application", subtitle: "Startup, updates, setup, and app information.")
            VStack(spacing: AirwaveLayout.cardSpacing) {
                navigationCard(.equalizer, icon: "slider.horizontal.3")
                navigationCard(.devices, icon: "headphones")
                AirwaveNavigationCard(
                    systemImage: "sparkles", title: "Setup & Troubleshooting",
                    subtitle: onboarding.isComplete && onboarding.needsSetupAttention
                        ? "Review current Airwave health issues and recovery steps."
                        : "Revisit the Airwave setup wizard.",
                    showsWarning: onboarding.needsSetupAttention
                ) {
                    onboarding.prepareForPresentation(.voluntary)
                    state.show(.setup, canReturnToSettings: true)
                }
                navigationCard(.application, icon: "gearshape")
            }
        }
    }

    private func navigationCard(_ page: SettingsPage, icon: String) -> some View {
        AirwaveNavigationCard(systemImage: icon, title: page.title, subtitle: page.subtitle) {
            state.selectSettingsPage(page)
        }
    }
}

private struct SoftwareUpdateRow: View {
    @ObservedObject private var updates = UpdateManager.shared

    private var status: (icon: String, color: Color, text: String) {
        let check = "arrow.triangle.2.circlepath.circle.fill"
        switch updates.state {
        case .idle: return (check, .secondary, "Airwave \(updates.installedVersion)")
        case .checking: return (check, .secondary, "Checking for updates…")
        case .current: return (check, .secondary, "Airwave \(updates.installedVersion) is up to date")
        case .available(let version): return ("arrow.down.circle.fill", .blue, "Airwave \(version) is available")
        case .error(let message): return ("exclamationmark.triangle.fill", .orange, "Update check failed: \(message)")
        }
    }

    var body: some View {
        let display = status
        AirwaveSettingsRow(icon: display.icon, title: "Software Update", subtitle: display.text,
                           iconColor: display.color, subtitleLineLimit: 2) {
            Group {
                switch updates.state {
                case .checking: ProgressView()
                case .available: Button("Update…", action: updates.presentAvailableUpdate)
                default: Button("Check for Updates…", action: updates.checkForUpdates)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(updates.state != .checking && !updates.canCheckForUpdates)
        }
    }
}
