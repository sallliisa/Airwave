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
        case .effect:
            ("Add Effects", "slider.horizontal.3", "Add Audio Units for this output, or continue without effects.")
        case .finish:
            ("Finish Setup", "checkmark.seal", "Choose how Airwave starts and where it appears.")
        }
    }
}

@MainActor
private func setupButton(_ title: String, icon: String, size: CGFloat = 34, prominent: Bool = false,
                         tint: Color = .secondary, background: Color = HostAppearance.hover,
                         action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: icon)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(prominent ? HostAppearance.canvas : tint)
            .frame(width: size, height: size)
            .background(prominent ? Color.primary.opacity(0.92) : background, in: Circle())
            .contentShape(.circle)
    }
    .buttonStyle(.plain)
    .controlTitle(title)
}

struct HostSetupProgress: View {
    @ObservedObject var host: HostController
    @Binding var step: HostSetupStep

    var body: some View {
        HStack(spacing: 7) {
            ForEach(HostSetupStep.allCases) { item in
                setupButton(item.presentation.title, icon: item.presentation.icon, size: 32,
                            prominent: step == item, tint: tint(for: item), background: .clear) {
                    step = item
                }
                .accessibilityAddTraits(step == item ? .isSelected : [])
                .accessibilityIdentifier("setup-step-\(item.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup progress")
    }

    private func tint(for item: HostSetupStep) -> Color {
        if item == .capture, case .failed = host.captureCheck { return .orange }
        return item.index <= step.index ? .primary : .secondary
    }
}

struct HostSetupView: View {
    @ObservedObject var host: HostController
    @ObservedObject var shell: ShellModel
    @Binding var step: HostSetupStep

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingEffects = false

    private var currentOutput: HostDeviceTarget? {
        host.outputDevices.first(where: \.isCurrent)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            stepContent
                .id(step)
                .transition(.opacity)
                .padding(.bottom, 64)

            footer.padding(.horizontal, 24).padding(.bottom, 24)
        }
        .animation(reduceMotion ? nil : HostAppearance.pageFade, value: step)
        .sheet(isPresented: $showingEffects) {
            EffectPicker(host: host, allowsMultiple: true) { component in
                guard let currentOutput else { return false }
                host.selectEditingDevice(currentOutput.id)
                return host.addEditing(component)
            }
        }
        .onChange(of: currentOutput?.id) { _, _ in showingEffects = false }
    }

    private var canFinish: Bool {
        guard currentOutput != nil else { return false }
        switch host.captureCheck {
        case .verified: return true
        case .idle: return shell.setupCompleted
        case .checking, .failed: return false
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case .welcome: welcomePage
        case .capture: setupPage(capturePage)
        case .effect: setupPage(effectPage)
        case .finish: setupPage(finishPage)
        }
    }

    private func setupPage(_ content: some View) -> some View {
        HostPage(title: step.presentation.title, subtitle: step.presentation.subtitle, spacing: 24) {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 30).padding(.vertical, 24)
        .frame(maxWidth: 680, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private var capturePage: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch host.captureCheck {
            case .idle:
                Text("The test plays a short sound. If prompted, allow system audio recording.")
                    .foregroundStyle(.secondary)
                captureButton("Test Audio Access")
            case .checking:
                ProgressView("Testing audio access…").controlSize(.small)
            case .verified:
                infoCard("System audio is ready", icon: "checkmark.circle.fill", color: .green)
                captureButton("Test Again")
            case .failed(let reason):
                infoCard("Audio access test failed", icon: "exclamationmark.triangle.fill",
                         detail: reason, color: .orange)
                HStack {
                    Button("Open System Settings", action: host.openCaptureSettings)
                    captureButton("Test Again")
                }
            }
        }
    }

    private var effectPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(host.outputName)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add Effects…") {
                    host.rescan()
                    showingEffects = true
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(currentOutput == nil)
                .accessibilityIdentifier("setup-add-effect")
            }
            if let currentOutput, currentOutput.id == host.editingDeviceUID, !host.editingSlots.isEmpty {
                EffectChain(host: host)
                    .id(currentOutput.id)
            }
        }
    }

    private var finishPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            if canFinish {
                infoCard("Audio output ready", icon: "speaker.wave.2", detail: host.outputName, color: .green)
            } else {
                infoCard("Audio access is required", icon: "exclamationmark.triangle.fill",
                         detail: "Run the audio test to finish setup.", color: .orange)
                Button("Review Audio Access") { step = .capture }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            HostPreferenceRows(shell: shell)
        }
    }

    private func captureButton(_ title: String) -> some View {
        Button(title, action: host.checkCapturePermission)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityIdentifier("test-capture")
    }

    private func infoCard(_ title: String, icon: String, detail: String? = nil, color: Color = .secondary) -> some View {
        HostSettingsRow(icon: icon, title: title, subtitle: detail, iconColor: color) { EmptyView() }
            .padding(.vertical, 4)
            .hostPanel()
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if shell.setupCompleted {
                Button(action: shell.returnFromSetup) {
                    Label("Exit Setup", systemImage: "chevron.left")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("exit-setup")
            }
            Spacer()
            if step != .welcome {
                let finishing = step == .finish
                let blocked = finishing && !canFinish
                setupButton("Back", icon: "chevron.left") {
                    step = HostSetupStep.allCases[step.index - 1]
                }
                .accessibilityIdentifier("setup-back")

                setupButton(
                    finishing ? "Finish Setup" : "Continue",
                    icon: finishing ? "play.fill" : "arrow.right",
                    prominent: true
                ) {
                    if step == .finish {
                        guard canFinish else { return }
                        shell.finishSetup()
                    } else {
                        step = HostSetupStep.allCases[step.index + 1]
                    }
                }
                .disabled(blocked)
                .opacity(blocked ? 0.35 : 1)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier(finishing ? "finish-setup" : "setup-next")
            }
        }
        .frame(minHeight: 34)
    }

    private var welcomePage: some View {
        VStack(spacing: 22) {
            Image("AirwaveWelcomeIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text("Airwave")
                    .font(.system(size: 38, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("setup-welcome-title")
                Text(HostSetupStep.welcome.presentation.subtitle)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .frame(maxWidth: 360)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button { step = .capture } label: {
                HStack(spacing: 8) {
                    Text("Get Started")
                    Image(systemName: "arrow.right")
                        .accessibilityHidden(true)
                }
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("setup-next")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
