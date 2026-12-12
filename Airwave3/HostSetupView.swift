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

struct HostSetupProgress: View {
    @ObservedObject var host: HostController
    @Binding var step: HostSetupStep

    var body: some View {
        HStack {
            ForEach(HostSetupStep.allCases) { item in
                Button { step = item } label: {
                    Image(systemName: item.presentation.icon)
                        .foregroundStyle(step == item ? HostAppearance.canvas : tint(item))
                        .frame(width: 32, height: 32)
                        .background(step == item ? Color.primary : .clear, in: Circle())
                        .contentShape(.circle)
                }
                .controlTitle(item.presentation.title)
                .accessibilityAddTraits(step == item ? .isSelected : [])
                .accessibilityIdentifier("setup-step-\(item.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup progress")
    }

    private func tint(_ item: HostSetupStep) -> Color {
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

    private var output: HostDeviceTarget? { host.outputDevices.first(where: \.isCurrent) }
    private var canFinish: Bool {
        guard output != nil else { return false }
        switch host.captureCheck {
        case .verified: return true
        case .idle: return shell.setupCompleted
        case .checking, .failed: return false
        }
    }

    var body: some View {
        VStack {
            if step == .welcome {
                VStack(spacing: 16) {
                    Image("AirwaveWelcomeIcon").resizable().frame(width: 96, height: 96).accessibilityHidden(true)
                    Text("Airwave").font(.system(size: 38, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("setup-welcome-title")
                    Text(step.presentation.subtitle).multilineTextAlignment(.center).foregroundStyle(.secondary)
                        .frame(width: 360).fixedSize(horizontal: false, vertical: true)
                    Button("Get Started", systemImage: "arrow.right") { step = .capture }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("setup-next")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HostPage(title: step.presentation.title, subtitle: step.presentation.subtitle) {
                    content
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 26)
                .id(step)
            }
            HStack {
                if shell.setupCompleted {
                    Button("Exit Setup", systemImage: "chevron.left", action: shell.returnFromSetup)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("exit-setup")
                }
                Spacer()
                if step != .welcome {
                    let finishing = step == .finish
                    Button("Back", systemImage: "chevron.left") { step = HostSetupStep.allCases[step.index - 1] }
                        .accessibilityIdentifier("setup-back")
                    Button(finishing ? "Finish Setup" : "Continue", systemImage: finishing ? "play.fill" : "arrow.right") {
                        if finishing { shell.finishSetup() }
                        else { step = HostSetupStep.allCases[step.index + 1] }
                    }
                    .disabled(finishing && !canFinish)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(finishing ? "finish-setup" : "setup-next")
                }
            }
            .frame(height: 34)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: step)
        .sheet(isPresented: $showingEffects) {
            EffectPicker(host: host, allowsMultiple: true) { component in
                guard let output else { return false }
                host.selectEditingDevice(output.id)
                return host.addEditing(component)
            }
        }
        .onChange(of: output?.id) { showingEffects = false }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome: EmptyView()
        case .capture:
            switch host.captureCheck {
            case .idle:
                Text("The test plays a short sound. If prompted, allow system audio recording.")
                captureButton("Test Audio Access")
            case .checking:
                ProgressView("Testing audio access…").controlSize(.small)
            case .verified:
                Label("System audio is ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                captureButton("Test Again")
            case .failed(let reason):
                Label("Audio access test failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(reason)
                HStack {
                    Button("Open System Settings", action: host.openCaptureSettings)
                    captureButton("Test Again")
                }
            }
        case .effect:
            HStack {
                Text(host.outputName).foregroundStyle(.secondary)
                Spacer()
                Button("Add Effects…") {
                    host.rescan()
                    showingEffects = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(output == nil)
                .accessibilityIdentifier("setup-add-effect")
            }
            if let output, output.id == host.editingDeviceUID, !host.editingSlots.isEmpty {
                EffectChain(host: host).id(output.id)
            }
        case .finish:
            if canFinish {
                Label("Audio output ready", systemImage: "speaker.wave.2").foregroundStyle(.green)
                Text(host.outputName)
            } else {
                Label("Audio access is required", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Run the audio test to finish setup.")
                Button("Review Audio Access") { step = .capture }.buttonStyle(.borderedProminent)
            }
            HostPreferenceRows(shell: shell)
        }
    }

    private func captureButton(_ title: String) -> some View {
        Button(title, action: host.checkCapturePermission)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("test-capture")
    }
}
