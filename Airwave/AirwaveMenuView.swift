import SwiftUI

struct MenuBarLabel: View {
    var body: some View {
        Image("AirwaveMark")
            .renderingMode(.template)
            .accessibilityLabel("Airwave")
    }
}

private struct MenuRow: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity)
            .padding(.horizontal, AirwaveLayout.menuRowHorizontalPadding)
            .padding(.vertical, AirwaveLayout.menuRowVerticalPadding)
            .background(isHovered ? Color.primary.opacity(0.08) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

struct AirwaveMenuView: View {
    @EnvironmentObject private var viewModel: MenuBarViewModel
    @ObservedObject private var hrirManager = HRIRManager.shared
    @ObservedObject private var profiles = DeviceProfileManager.shared
    @ObservedObject private var onboarding = OnboardingViewModel.shared
    @State private var isPresetExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                AirwaveBrandHeader(markSize: 16, titleFont: .system(size: 13, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().padding(.horizontal, AirwaveLayout.menuDividerInset)

            presets
                .padding(.vertical, AirwaveLayout.menuGroupPadding)

            Divider().padding(.horizontal, AirwaveLayout.menuDividerInset)

            VStack(spacing: 2) {
                if onboarding.shouldShowSetupMenuItem {
                    menuAction(
                        title: onboarding.isComplete ? "Troubleshoot Airwave…" : "Complete Set Up…",
                        showWarning: true
                    ) {
                        viewModel.closeMenuBarPopover()
                        onboarding.prepareForPresentation(.voluntary)
                        SettingsWindowPresenter.present(.setup)
                    }
                }
                menuAction(title: "Settings") {
                    viewModel.closeMenuBarPopover()
                    SettingsWindowPresenter.present(.settings)
                }
            }
            .padding(.vertical, AirwaveLayout.menuGroupPadding)

            Divider().padding(.horizontal, AirwaveLayout.menuDividerInset)

            menuAction(title: "Quit Airwave") { viewModel.quitApp() }
                .padding(.vertical, AirwaveLayout.menuGroupPadding)
        }
        .frame(width: 280)
        .padding(.horizontal, AirwaveLayout.menuOuterPadding)
        .padding(.vertical, AirwaveLayout.menuGroupPadding)
    }

    private var presets: some View {
        let current = hrirManager.presets.first { $0.id == profiles.currentProfile?.hrirPresetID }
        return VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isPresetExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isPresetExpanded ? 90 : 0))
                    Text("HRIR Preset").foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    if !isPresetExpanded {
                        Text(current?.name ?? "None").foregroundStyle(.secondary)
                            .lineLimit(1).frame(maxWidth: 140, alignment: .trailing)
                    }
                }
                .font(.system(size: 12))
                .modifier(MenuRow())
            }
            .buttonStyle(.plain)

            if isPresetExpanded {
                VStack(spacing: 0) {
                    presetRow(nil, selected: current == nil)
                    ForEach(MenuBarViewModel.sortedPresets(hrirManager.presets)) { preset in
                        presetRow(preset, selected: current?.id == preset.id)
                    }
                }
                .padding(.leading, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func presetRow(_ preset: HRIRPreset?, selected: Bool) -> some View {
        Button { viewModel.selectPreset(preset) } label: {
            HStack(spacing: 6) {
                Text(preset?.name ?? "None").font(.system(size: 12)).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tint)
                }
            }
            .modifier(MenuRow())
        }
        .buttonStyle(.plain)
    }

    private func menuAction(title: String, showWarning: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                Spacer()
                if showWarning { Text("⚠️") }
            }
            .modifier(MenuRow())
        }
        .buttonStyle(.plain)
    }
}
