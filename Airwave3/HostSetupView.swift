import SwiftUI

enum HostSetupStep: String, CaseIterable, Identifiable {
    case welcome, capture, effect, finish
    var id: Self { self }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    var presentation: (title: String, icon: String, subtitle: String) {
        switch self {
        case .welcome:
            ("Welcome", "sparkles", "A system-wide audio host for Mac with effect chains for each output and volume control for each app.")
        case .capture:
            ("Allow System Audio", "waveform.badge.mic", "Airwave needs audio access to apply effects and adjust app volume.")
        case .effect: ("Add Effects", "slider.horizontal.3", "Add Audio Units for this output, or continue without effects.")
        case .finish: ("Finish Setup", "checkmark.seal", "Choose how Airwave starts and where it appears.")
        }
    }
}

struct HostSetupProgress: View {
    @ObservedObject var host: HostController
    @Binding var step: HostSetupStep
    var body: some View {
        HStack(spacing: 7) {
            ForEach(HostSetupStep.allCases) { item in
                Button { step = item } label: {
                    Image(systemName: item.presentation.icon).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(step == item ? HostAppearance.canvas : tint(item))
                        .frame(width: 32, height: 32).background { Circle().fill(step == item ? Color.primary.opacity(0.92) : .clear) }
                        .contentShape(.circle)
                }
                .buttonStyle(.plain).controlTitle(item.presentation.title).accessibilityAddTraits(step == item ? .isSelected : [])
                .accessibilityIdentifier("setup-step-\(item.rawValue)")
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Setup progress")
    }

    private func tint(_ item: HostSetupStep) -> Color {
        if item == .capture, case .failed = host.captureCheck { return .orange }
        return item.index <= step.index ? .primary : .secondary
    }
}

struct HostSetupView: View {
    @ObservedObject var host: HostController
    @ObservedObject var shell: ShellModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var output: HostDeviceTarget? { host.outputDevices.first(where: \.isCurrent) }
    private var canFinish: Bool {
        output != nil && (host.captureCheck == .verified || (shell.setupCompleted && host.captureCheck == .idle))
    }
    var body: some View {
        let step = shell.setupCheckpoint
        ZStack(alignment: .bottom) {
            stepPage(step).id(step).transition(.opacity).padding(.bottom, 64)
            HStack(spacing: 10) {
                if shell.setupCompleted {
                    Button("Exit Setup", systemImage: "chevron.left", action: shell.returnFromSetup)
                        .font(.callout).foregroundStyle(.secondary).buttonStyle(.plain).accessibilityIdentifier("exit-setup")
                }
                Spacer()
                if step != .welcome {
                    let finishing = step == .finish
                    let blocked = finishing && !canFinish
                    navigation("Back", icon: "chevron.left", prominent: false) { shell.setupCheckpoint = HostSetupStep.allCases[step.index - 1] }
                        .accessibilityIdentifier("setup-back")
                    navigation(finishing ? "Finish Setup" : "Continue", icon: finishing ? "play.fill" : "arrow.right", prominent: true) {
                        if finishing { shell.finishSetup() }
                        else { shell.setupCheckpoint = HostSetupStep.allCases[step.index + 1] }
                    }
                    .disabled(blocked).opacity(blocked ? 0.35 : 1)
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier(finishing ? "finish-setup" : "setup-next")
                }
            }
            .frame(minHeight: 34).padding(.horizontal, 24).padding(.bottom, 24)
        }
        .animation(reduceMotion ? nil : HostAppearance.pageFade, value: step)
    }

    @ViewBuilder private func stepPage(_ page: HostSetupStep) -> some View {
        if page == .welcome {
            welcome
        } else {
            hostPage(title: page.presentation.title, subtitle: page.presentation.subtitle, spacing: 24) {
                VStack(alignment: .leading, spacing: page == .finish ? 16 : 12) { content(for: page) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 30).padding(.vertical, 24)
            .frame(maxWidth: 680, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private var welcome: some View {
        VStack(spacing: 22) {
            Image("AirwaveWelcomeIcon").resizable().scaledToFit().frame(width: 96, height: 96).accessibilityHidden(true)
            VStack(spacing: 8) {
                Text("Airwave").font(.system(size: 38, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("setup-welcome-title")
                Text(HostSetupStep.welcome.presentation.subtitle).font(.system(size: 14)).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary).lineSpacing(3).frame(maxWidth: 360).fixedSize(horizontal: false, vertical: true)
            }
            Button { shell.setupCheckpoint = .capture } label: {
                HStack(spacing: 8) {
                    Text("Get Started")
                    Image(systemName: "arrow.right").accessibilityHidden(true)
                }
                .font(.system(size: 13, weight: .semibold)).padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            .controlSize(.large).keyboardShortcut(.defaultAction).accessibilityIdentifier("setup-next")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func navigation(_ title: String, icon: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(prominent ? HostAppearance.canvas : Color.secondary)
                .frame(width: 34, height: 34)
                .background(prominent ? Color.primary.opacity(0.92) : .white.opacity(0.08), in: Circle()).contentShape(.circle)
        }
        .buttonStyle(.plain).controlTitle(title)
    }

    private func info(_ title: String, _ icon: String, _ color: Color, _ detail: String? = nil) -> some View {
        hostSettingsRow(icon: icon, title: title, subtitle: detail, iconColor: color) { EmptyView() }
            .padding(.vertical, 4).hostPanel()
    }

    @ViewBuilder private func content(for page: HostSetupStep) -> some View {
        switch page {
        case .welcome: EmptyView()
        case .capture:
            switch host.captureCheck {
            case .idle: Text("The test plays a short sound. If prompted, allow system audio recording.").foregroundStyle(.secondary)
                captureButton("Test Audio Access")
            case .checking: ProgressView("Testing audio access…").controlSize(.small)
            case .verified: info("System audio is ready", "checkmark.circle.fill", .green)
                captureButton("Test Again")
            case .failed(let reason):
                info("Audio access test failed", "exclamationmark.triangle.fill", .orange, reason)
                HStack {
                    Button("Open System Settings", action: host.openCaptureSettings)
                    captureButton("Test Again")
                }
            }
        case .effect:
            HStack {
                Text(host.outputName).foregroundStyle(.secondary)
                Spacer()
                AddEffectButton(host: host, device: output, setup: true).controlSize(.small)
            }
            if let output, output.id == host.editingDeviceUID, !host.editingSlots.isEmpty {
                EffectChain(host: host).id(output.id)
            }
        case .finish:
            if canFinish {
                info("Audio output ready", "speaker.wave.2", .green, host.outputName)
            } else {
                info("Audio access is required", "exclamationmark.triangle.fill", .orange, "Run the audio test to finish setup.")
                Button("Review Audio Access") { shell.setupCheckpoint = .capture }.buttonStyle(.borderedProminent).controlSize(.small)
            }
            HostPreferenceRows(shell: shell)
        }
    }

    private func captureButton(_ title: String) -> some View {
        Button(title, action: host.checkCapturePermission).buttonStyle(.borderedProminent).controlSize(.small)
            .accessibilityIdentifier("test-capture")
    }
}
