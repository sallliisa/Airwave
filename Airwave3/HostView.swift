import AppKit
import SwiftUI

enum HostAppearance {
    static let canvas = Color(white: 17.0 / 255)
    static let raised = Color(white: 29.0 / 255)
    static let hover = Color.white.opacity(0.08)
    static let cornerRadius: CGFloat = 8
    static let audioScrollClip = UnevenRoundedRectangle(
        topLeadingRadius: cornerRadius, topTrailingRadius: cornerRadius
    )
    static let audioPageSpacing: CGFloat = 14
    static let audioSectionHeaderHeight: CGFloat = 28
    static let audioRowHeight: CGFloat = 52
    static let volumeSliderHeight: CGFloat = 40
    static let setupPageAnimation = Animation.smooth(duration: 0.3)
    static let pageFade = Animation.easeInOut(duration: 0.16)

    static func powerTint(isOn: Bool) -> Color {
        isOn ? .primary : .secondary
    }
}

@MainActor
struct HostWindow: View {
    static let contentSize = CGSize(width: 720, height: 540)

    @ObservedObject var host: HostController
    @ObservedObject var shell: ShellModel
    @ObservedObject var updates: HostUpdateManager
    let requestQuit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmsQuit = false

    private var showsSetup: Bool { shell.page == .setup }
    private var modeTransition: AnyTransition { reduceMotion ? .opacity : .hostPageReveal }
    private var selectedTab: ShellPage {
        switch shell.page {
        case .setup: .effects
        case .effects, .mixer, .settings: shell.page
        }
    }

    private var setupStep: Binding<HostSetupStep> {
        Binding(
            get: { HostSetupStep(rawValue: shell.setupCheckpoint) ?? .welcome },
            set: { shell.setupCheckpoint = $0.rawValue }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            ZStack(alignment: .top) {
                if showsSetup {
                    HostSetupView(host: host, shell: shell, step: setupStep)
                        .transition(modeTransition)
                } else {
                    workspace
                        .transition(modeTransition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: Self.contentSize.width, height: Self.contentSize.height)
        .background(HostAppearance.canvas.ignoresSafeArea())
        .clipped()
        .animation(reduceMotion ? nil : HostAppearance.setupPageAnimation, value: showsSetup)
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .confirmationDialog("Quit Airwave?", isPresented: $confirmsQuit) {
            Button("Quit Airwave", role: .destructive, action: requestQuit)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Audio processing will stop.")
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Color.clear.frame(height: 44)
                .overlay(alignment: .leading) {
                    HStack(spacing: 4) {
                        HostBrand()
                        if !showsSetup, let notice = host.processingNotice, notice.isWarning {
                            HostNoticeButton(notice: notice, openTroubleshooting: openTroubleshooting)
                                .accessibilityIdentifier("route-status")
                                .transition(modeTransition)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

            ZStack {
                if showsSetup {
                    HostSetupProgress(host: host, step: setupStep)
                        .transition(modeTransition)
                } else {
                    tabs.transition(modeTransition)
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            Color.clear.frame(height: 44)
                .overlay(alignment: .trailing) {
                    HStack(spacing: 4) {
                        if !showsSetup {
                            HostProcessingButton(host: host)
                                .transition(modeTransition)
                        }
                        if shell.setupCompleted {
                            quitButton.transition(modeTransition)
                        }
                    }
                }
        }
        .frame(height: 44)
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var workspace: some View {
        ZStack(alignment: .topLeading) {
            pageContent
                .id(selectedTab)
                .transition(.opacity)
        }
        .animation(reduceMotion || showsSetup ? nil : HostAppearance.pageFade, value: selectedTab)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch selectedTab {
        case .effects:
            HostEffectsPage(host: host).padding([.top, .horizontal], 24)
        case .mixer:
            HostMixerPage(host: host).padding([.top, .horizontal], 24)
        case .settings:
            HostSettingsPage(shell: shell, updates: updates).padding(24)
        case .setup:
            EmptyView()
        }
    }

    private func openTroubleshooting() {
        shell.showSetup()
        setupStep.wrappedValue = .capture
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            HostWorkspaceButton(title: "Mixer", icon: "slider.vertical.3", isSelected: shell.page == .mixer) {
                shell.page = .mixer
            }
            .accessibilityIdentifier("app-mixer")
            HostWorkspaceButton(title: "Effects", icon: "slider.horizontal.3",
                                isSelected: shell.page == .effects,
                                action: shell.showEffects)
                .accessibilityIdentifier("effects")
            HostWorkspaceButton(title: "Settings", icon: "gearshape", isSelected: shell.page == .settings) {
                shell.page = .settings
            }
            .accessibilityIdentifier("application-settings")
        }
    }

    private var quitButton: some View {
        HostHeaderIconButton(symbol: "rectangle.portrait.and.arrow.right", tint: .red) { confirmsQuit = true }
            .help("Quit Airwave")
            .accessibilityLabel("Quit Airwave")
            .accessibilityIdentifier("quit-host")
    }
}

private struct HostWorkspaceButton: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSelected ? Color.primary : .secondary)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background {
                    RoundedRectangle(cornerRadius: HostAppearance.cornerRadius)
                        .fill(isSelected ? HostAppearance.raised : isHovered ? HostAppearance.hover.opacity(0.45) : .clear)
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

@MainActor
private struct HostProcessingButton: View {
    @ObservedObject var host: HostController

    var body: some View {
        let state = host.isEnabled ? "On" : "Off"
        HostHeaderIconButton(symbol: "power", tint: HostAppearance.powerTint(isOn: host.isEnabled), title: state) {
            host.setEnabled(!host.isEnabled)
        }
        .help(host.isEnabled ? "Bypass all effects and app volume adjustments" : "Resume audio processing")
        .accessibilityLabel(host.isEnabled ? "Bypass Processing" : "Resume Processing")
        .accessibilityValue(state)
        .accessibilityIdentifier("global-bypass")
    }
}

private struct HostHeaderIconButton: View {
    let symbol: String
    let tint: Color
    var title: String? = nil
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                if let title {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 22, alignment: .leading)
                }
            }
            .foregroundStyle(tint)
            .frame(width: title == nil ? 34 : 62, height: 34)
            .background(hovered ? Color.white.opacity(0.16) : .clear, in: .rect(cornerRadius: HostAppearance.cornerRadius))
            .padding(5)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct HostNoticeButton: View {
    let notice: HostProcessingNotice
    var openTroubleshooting: (() -> Void)?
    @State private var showsDetails = false

    var body: some View {
        Button { showsDetails.toggle() } label: {
            Image(systemName: "exclamationmark.triangle")
                .font(.callout.weight(.medium))
                .foregroundStyle(.orange)
                .frame(width: 26, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .help(notice.message)
        .accessibilityLabel("Audio Issue")
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(notice.message).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("notice-details")
                if case .captureFailure = notice, let openTroubleshooting {
                    Button("Troubleshoot…") {
                        showsDetails = false
                        openTroubleshooting()
                    }
                    .accessibilityIdentifier("troubleshoot-capture")
                }
            }
            .padding(14)
            .frame(width: 260, alignment: .leading)
        }
    }
}

private struct HostAudioPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: HostAppearance.audioPageSpacing) {
            HostPageHeader(title: title, subtitle: subtitle)
            content()
        }
    }
}

private struct HostEmptyState: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    var action: Button<Text>?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(spacing: 5) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 290)

            if let action {
                action.buttonStyle(.bordered)
                    .padding(.top, 2)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
private struct HostEffectsPage: View {
    @ObservedObject var host: HostController

    private enum ProfileAction {
        case resetEffects(HostDeviceTarget)
        case removeProfile(HostDeviceTarget)

        var title: String {
            switch self {
            case .resetEffects: "Reset Effects"
            case .removeProfile: "Remove Saved Profile"
            }
        }

        var message: String {
            switch self {
            case .resetEffects(let device):
                "This clears the effect chain for \(device.name)."
            case .removeProfile(let device):
                "This removes \(device.name) from Airwave, along with its saved effects and channel settings."
            }
        }
    }

    @State private var showingEffects = false
    @State private var configuringOutput: HostDeviceTarget?
    @State private var profileAction: ProfileAction?
    @State private var deviceActionsHovered = false
    @State private var liveOutputHovered = false
    @FocusState private var deviceActionsFocused: Bool

    private var devices: [HostDeviceTarget] { host.outputDevices }
    private var liveDevice: HostDeviceTarget? { devices.first(where: \.isCurrent) }

    private var editingDevice: HostDeviceTarget? {
        devices.first { $0.id == host.editingDeviceUID }
    }

    var body: some View {
        HostAudioPage(title: "Effects", subtitle: "Build an effect chain for each audio output.") {
            if host.editingSlots.isEmpty {
                emptyChain.overlay(alignment: .topLeading) {
                    if !devices.isEmpty { deviceBar }
                }
            } else {
                VStack(alignment: .leading, spacing: HostAppearance.audioPageSpacing) {
                    if !devices.isEmpty { deviceBar }
                    EffectChain(host: host)
                        .id(host.editingDeviceUID)
                        .contentMargins(.bottom, 24, for: .scrollContent)
                        .clipShape(HostAppearance.audioScrollClip)
                }
            }
        }
        .sheet(isPresented: $showingEffects) {
            EffectPicker(host: host) { component in
                guard host.editingDeviceUID != nil else { return false }
                host.addEditing(component)
                return true
            }
        }
        .sheet(item: $configuringOutput) { target in
            HostOutputConfigurationView(host: host, target: target)
        }
        .confirmationDialog(profileAction?.title ?? "", isPresented: Binding(
            get: { profileAction != nil },
            set: { if !$0 { profileAction = nil } }
        ), titleVisibility: .visible, presenting: profileAction) { action in
            Button(action.title, role: .destructive) {
                switch action {
                case .resetEffects(let device): host.resetEffects(for: device.id)
                case .removeProfile(let device): host.removeSavedProfile(for: device.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        .onChange(of: host.editingDeviceUID) { _, _ in
            showingEffects = false
            liveOutputHovered = false
        }
    }

    private var deviceBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                deviceMenu(editingDevice)
                if let editingDevice { deviceActions(for: editingDevice) }
            }
            if let editingDevice, !editingDevice.isCurrent, let live = liveDevice {
                Button(action: host.selectCurrentOutputForEditing) {
                    Label("Live Output", systemImage: "arrow.uturn.backward")
                        .font(.callout)
                        .foregroundStyle(liveOutputHovered ? Color.primary : .secondary)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { liveOutputHovered = $0 }
                .help("Edit the chain for \(live.name)")
                .accessibilityLabel("Edit Live Output")
                .accessibilityHint(live.name)
                .accessibilityIdentifier("live-output")
            }

            Spacer(minLength: 12)

            if editingDevice != nil {
                Button {
                    host.rescan()
                    showingEffects = true
                } label: {
                    Label("Add Effect…", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .accessibilityLabel("Add Effect")
                .accessibilityIdentifier("add-effect")
            }
        }
        .frame(minHeight: HostAppearance.audioSectionHeaderHeight)
    }

    private func deviceMenu(_ editingDevice: HostDeviceTarget?) -> some View {
        Menu {
            ForEach(devices) { device in
                Button {
                    host.selectEditingDevice(device.id)
                } label: {
                    if device.id == editingDevice?.id {
                        Label(device.name, systemImage: "checkmark")
                    } else if device.isCurrent {
                        Label(device.name, systemImage: "speaker.wave.2")
                    } else {
                        Text(device.name)
                    }
                }
                .accessibilityIdentifier("edit-device.\(device.id)")
            }
        } label: {
            HStack(spacing: 6) {
                if editingDevice?.isCurrent == true {
                    Image(systemName: "speaker.wave.2").accessibilityHidden(true)
                }
                Text(editingDevice?.name ?? "Choose Device")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 190)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(devicePickerHelp(for: editingDevice))
        .accessibilityLabel("Editing audio device")
        .accessibilityValue(editingDevice.map { $0.isCurrent ? "\($0.name), live output" : $0.name } ?? "")
        .accessibilityIdentifier("current-output")
    }

    private func devicePickerHelp(for device: HostDeviceTarget?) -> String {
        guard let device else { return "Choose Device" }
        if !device.isCurrent, let liveDevice {
            return "Editing \(device.name). \(liveDevice.name) is the live output."
        }
        return device.name
    }

    private func deviceActions(for device: HostDeviceTarget) -> some View {
        let action: ProfileAction = device.isConnected ? .resetEffects(device) : .removeProfile(device)
        return HostActionMenuButton(title: "More actions for \(device.name)", groups: [
            [.init(title: "Configure Output…",
                   isEnabled: (2...16).contains(device.outputChannelCount) || device.outputChannels != nil) {
                configuringOutput = device
            }],
            [.init(title: "\(action.title)…", isEnabled: device.isConnected ? !host.editingSlots.isEmpty : device.hasProfile,
                   isDestructive: true) {
                profileAction = action
            }]
        ], hovered: deviceActionsHovered, focused: deviceActionsFocused, compact: true)
        .onHover { deviceActionsHovered = $0 }
        .focused($deviceActionsFocused)
        .accessibilityIdentifier("device-actions")
    }

    @ViewBuilder
    private var emptyChain: some View {
        if editingDevice != nil {
            HostEmptyState(icon: "slider.horizontal.3", title: "No effects yet",
                           detail: "Add an Audio Unit to process audio for this output.")
        } else if !devices.isEmpty {
            HostEmptyState(icon: "speaker.wave.2", title: "Choose a device",
                           detail: "Pick an output to edit its effect chain.")
        } else {
            HostEmptyState(icon: "speaker.slash", title: "No audio output",
                           detail: "Connect a supported output to add effects.")
        }
    }
}

struct HostBrand: View {
    var markSize: CGFloat = 24
    var titleFont: Font = .headline

    var body: some View {
        HStack(spacing: markSize > 16 ? 12 : 8) {
            Image("AirwaveMark")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: markSize, height: markSize)
                .accessibilityHidden(true)
            Text("Airwave").font(titleFont)
        }
    }
}

private struct HostPageHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct HostSettingsRow<Trailing: View>: View {
    let icon: String
    let title: String
    var subtitle: String?
    var iconColor: Color = .secondary
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(iconColor)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12))
                if let subtitle {
                    Text(subtitle).font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
    }
}

struct HostCompactPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HostPageHeader(title: title, subtitle: subtitle)
            content()
        }
        .padding(.horizontal, 30)
        .padding(.top, 24)
        .padding(.bottom, 24)
        .frame(maxWidth: 680, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

private struct HostOutputConfigurationView: View {
    @ObservedObject var host: HostController
    let target: HostDeviceTarget
    @Environment(\.dismiss) private var dismiss
    @State private var left: Int
    @State private var right: Int
    @State private var error: String?

    init(host: HostController, target: HostDeviceTarget) {
        self.host = host
        self.target = target
        let pair = target.outputChannels ?? target.preferredOutputChannels ?? StereoOutputChannels(left: 1, right: 2)
        _left = State(initialValue: pair.left)
        _right = State(initialValue: pair.right)
    }

    private var current: HostDeviceTarget? { host.outputDevices.first { $0.id == target.id } }
    private var channelCount: Int { current?.outputChannelCount ?? 0 }
    private var available: Bool { (2...16).contains(channelCount) }
    private var pair: StereoOutputChannels { StereoOutputChannels(left: left, right: right) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Configure Output")
                .font(.title2.weight(.semibold))
            Text(target.name)
                .foregroundStyle(.secondary)
            Form {
                picker("Left output", selection: $left)
                picker("Right output", selection: $right)
            }
            .disabled(!available)
            if let message = error ?? validationMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            HStack {
                Button("Use macOS Default") { save(nil) }
                    .disabled(current?.outputChannels == nil)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save(pair) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(validationMessage != nil)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onChange(of: left) { error = nil }
        .onChange(of: right) { error = nil }
    }

    private var validationMessage: String? {
        if !available { return "Reconnect this output to choose its channels." }
        if left == right { return "Choose different channels for left and right." }
        if !pair.isInRange(channelCount: channelCount) { return "The saved channel pair is unavailable on this output." }
        return nil
    }

    private func picker(_ title: String, selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            if available {
                ForEach(1...channelCount, id: \.self) { channel in
                    Text("Channel \(channel)").tag(channel)
                }
            }
            if !(available && (1...channelCount).contains(selection.wrappedValue)) {
                Text("Channel \(selection.wrappedValue) (Unavailable)").tag(selection.wrappedValue)
            }
        }
    }

    private func save(_ pair: StereoOutputChannels?) {
        do {
            try host.configureOutput(for: target.id, channels: pair)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

@MainActor
private struct HostMixerPage: View {
    @ObservedObject var host: HostController

    var body: some View {
        let recent = host.mixerRows.filter(\.isRecent)
        let saved = host.mixerRows.filter { $0.isAdjusted && !$0.isRecent }
        let connectedDevices = host.connectedOutputDevices
        let routableDevices = connectedDevices.filter(\.canRouteApps)
        HostAudioPage(title: "Mixer", subtitle: "Set volume and output for individual apps.") {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: HostAppearance.audioPageSpacing) {
                        sectionHeading("Applications")
                        if recent.isEmpty {
                            Text("Play audio to see apps here.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            appRows(recent, routableDevices: routableDevices)
                        }
                        if !saved.isEmpty {
                            HostMixerDisclosure(title: "Saved Adjustments", identifier: "saved-adjustments") {
                                appRows(saved, routableDevices: routableDevices)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: HostAppearance.audioPageSpacing) {
                        sectionHeading("Output Devices")
                        HostOutputVolumeRows(host: host, devices: connectedDevices)
                    }
                }
            }
            .contentMargins(.bottom, 24, for: .scrollContent)
            .clipShape(HostAppearance.audioScrollClip)
            .accessibilityIdentifier("app-mixer-list")
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 1)
                .accessibilityHidden(true)
        }
        .frame(minHeight: HostAppearance.audioSectionHeaderHeight)
    }

    private func appRows(_ rows: [AppMixerRow], routableDevices: [HostDeviceTarget]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(rows) { row in
                HostMixerRow(host: host, row: row, routableDevices: routableDevices,
                             fallbackOutputName: host.appOutputFallback(for: row))
                if rows.last?.id != row.id { Divider().padding(.leading, 42) }
            }
        }
        .background(HostAppearance.raised, in: .rect(cornerRadius: HostAppearance.cornerRadius))
    }
}

private struct HostMixerDisclosure<Content: View>: View {
    let title: String
    let identifier: String
    var font: Font = .callout.weight(.medium)
    var trailingChevron = false
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    if !trailingChevron { chevron }
                    Text(title).font(font)
                    Spacer(minLength: 0)
                    if trailingChevron { chevron }
                }
                .frame(minHeight: 20)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier(identifier)

            if isExpanded {
                content().transition(.opacity)
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .frame(width: 10)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

@MainActor
private struct HostOutputVolumeRows: View {
    @ObservedObject var host: HostController
    let devices: [HostDeviceTarget]
    var compact = false

    var body: some View {
        if devices.isEmpty {
            Text("No connected outputs.")
                .font(compact ? .caption : .callout)
                .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 0) {
                ForEach(devices) { device in
                    HStack(spacing: 8) {
                        Text(device.name)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .frame(width: compact ? 134 : 184, alignment: .leading)
                            .help(device.name)
                        if let volume = host.outputVolumes[device.id] {
                            let level = Binding(get: { host.outputVolumes[device.id] ?? volume },
                                                set: { host.setOutputVolume($0, for: device.id) })
                            HostVolumeSlider(value: level, maximum: 1, label: "\(device.name) volume",
                                             identifier: "output-volume.\(device.id)")
                                .frame(height: HostAppearance.volumeSliderHeight)
                        } else {
                            Spacer()
                            Text("Volume unavailable")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, compact ? 0 : 12)
                    .frame(height: compact ? HostAppearance.volumeSliderHeight : HostAppearance.audioRowHeight)
                    .overlay(alignment: .bottom) {
                        if !compact, devices.last?.id != device.id { Divider().padding(.leading, 12) }
                    }
                }
            }
            .background(compact ? Color.clear : HostAppearance.raised, in: .rect(cornerRadius: HostAppearance.cornerRadius))
        }
    }
}

@MainActor
private struct HostMixerRow: View {
    let host: HostController
    let row: AppMixerRow
    var compact = false
    var routableDevices: [HostDeviceTarget] = []
    var fallbackOutputName: String?

    private var muteAction: String { row.isMuted ? "Unmute \(row.name)" : "Mute \(row.name)" }

    private var outputMenu: some View {
        let selected = routableDevices.first { $0.id == row.output?.uid }?.name ?? row.output?.name
        let title = fallbackOutputName.map { "Using \($0)" } ?? selected ?? "Follow System Output"
        return Menu {
            outputOption("Follow System Output", uid: nil)
            if let pin = row.output, !routableDevices.contains(where: { $0.id == pin.uid }) {
                Label("\(pin.name) (Unavailable)", systemImage: "checkmark")
            }
            if !routableDevices.isEmpty {
                Divider()
                ForEach(routableDevices) { device in
                    outputOption(device.name, uid: device.id)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundStyle(.secondary)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .help(fallbackOutputName.map { "Pinned to \(selected ?? row.output?.name ?? "output"). Using \($0)." } ?? title)
        .accessibilityLabel("\(row.name) output")
        .accessibilityValue(title)
        .accessibilityIdentifier("app-mixer-output.\(row.id)")
    }

    private func outputOption(_ name: String, uid: String?) -> some View {
        Button {
            host.setAppOutput(uid, for: row.id)
        } label: {
            if row.output?.uid == uid {
                Label(name, systemImage: "checkmark")
            } else {
                Text(name)
            }
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon = row.icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "app").foregroundStyle(.secondary)
                }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(row.name)
                    .accessibilityIdentifier("app-mixer-name.\(row.id)")
                if !compact { outputMenu }
            }
            .frame(width: compact ? 106 : 156, alignment: .leading)

            let level = Binding(get: { host.mixerRows.first(where: { $0.id == row.id })?.volume ?? row.volume },
                                set: { host.setAppVolume($0, for: row.id) })
            HostVolumeSlider(value: level, maximum: 100, label: "\(row.name) volume",
                             identifier: "app-mixer-volume.\(row.id)", isMuted: row.isMuted)
                .frame(height: HostAppearance.volumeSliderHeight)

            Button {
                host.setAppMuted(!row.isMuted, for: row.id)
            } label: {
                Image(systemName: row.isMuted ? "speaker.slash" : "speaker.wave.2")
                    .foregroundStyle(row.isMuted ? Color.accentColor : .primary)
                    .frame(width: 30, height: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(muteAction)
            .accessibilityLabel(muteAction)
            .accessibilityIdentifier("app-mixer-mute.\(row.id)")

        }
        .padding(.horizontal, 12)
        .frame(height: compact ? HostAppearance.volumeSliderHeight : HostAppearance.audioRowHeight)
        .contentShape(.rect)
        .contextMenu {
            if !compact, row.isAdjusted, !row.isRecent {
                Button("Clear Saved Adjustment") { host.resetAppAdjustment(for: row.id) }
            }
        }
    }
}

private struct HostSettingsPage: View {
    @ObservedObject var shell: ShellModel
    @ObservedObject var updates: HostUpdateManager

    var body: some View {
        HostAudioPage(title: "Settings", subtitle: "Manage startup, menu bar access, and updates.") {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 0) {
                        HostPreferenceRows(shell: shell)
                    }
                    .background(HostAppearance.raised, in: .rect(cornerRadius: HostAppearance.cornerRadius))

                    utilityRows
                }
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
            }
        }
    }

    private var utilityRows: some View {
        VStack(spacing: 0) {
            Button(action: shell.showSetup) {
                HostSettingsRow(icon: "wrench.and.screwdriver", title: "Setup & Troubleshooting") {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Setup & Troubleshooting")
            .accessibilityIdentifier("setup-troubleshooting")

            Divider().padding(.leading, 42)
            HostSettingsRow(icon: "arrow.trianglehead.clockwise.rotate.90",
                            title: "Software Update", subtitle: updates.statusLabel) {
                if !updates.isAvailable {
                    Text("Unavailable in this build")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if updates.isChecking {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Checking for updates")
                } else {
                    Button(updates.actionTitle, action: updates.checkForUpdates)
                        .controlSize(.small)
                        .disabled(!updates.canCheck)
                        .accessibilityIdentifier("check-for-updates")
                }
            }
            Divider().padding(.leading, 42)
            HostSettingsRow(icon: "info", title: "Version") {
                Text(updates.installedVersion)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .background(HostAppearance.raised, in: .rect(cornerRadius: HostAppearance.cornerRadius))
    }
}

struct HostPreferenceRows: View {
    @ObservedObject var shell: ShellModel

    var body: some View {
        HostSettingsRow(icon: "play.circle.fill", title: "Launch at Login",
                        subtitle: shell.loginItemError,
                        iconColor: shell.loginItemError == nil ? .secondary : .orange) {
            Toggle("Launch at Login", isOn: Binding(get: { shell.launchesAtLogin }, set: shell.setLaunchAtLogin))
                .labelsHidden().toggleStyle(.switch)
                .accessibilityIdentifier("launch-at-login")
        }
        Divider().padding(.leading, 42)
        HostSettingsRow(icon: "menubar.rectangle", title: "Show in Menu Bar") {
            Toggle("Show in Menu Bar", isOn: Binding(get: { shell.showsMenuBar }, set: shell.setMenuBarVisible))
                .labelsHidden().toggleStyle(.switch)
                .accessibilityIdentifier("show-in-menu-bar")
        }
    }
}

@MainActor
struct HostMenuPopover: View {
    @ObservedObject var host: HostController
    @ObservedObject var shell: ShellModel
    let openWindow: () -> Void
    let openSetup: () -> Void
    let quit: () -> Void
    @State private var mixerRows: [AppMixerRow] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HostBrand(markSize: 16, titleFont: .system(size: 13, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            divider
            processingStatus
            if shell.setupCompleted {
                appVolume
                outputVolume
                divider
            }
            VStack(spacing: 2) {
                if !shell.setupCompleted {
                    HostMenuAction(title: "Complete Set Up…", action: openSetup)
                }
                HostMenuAction(title: "Settings…", action: openWindow)
            }
            .padding(.vertical, 4)
            divider
            HostMenuAction(title: "Quit Airwave", action: quit)
                .padding(.vertical, 4)
        }
        .frame(width: shell.setupCompleted ? 340 : 280)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .environment(\.colorScheme, .dark)
        .background(HostAppearance.canvas)
    }

    @ViewBuilder
    private var processingStatus: some View {
        let notice = host.processingNotice
        let canResume = shell.setupCompleted && !host.isEnabled
        if canResume || notice?.isWarning == true {
            VStack(alignment: .leading, spacing: 8) {
                if canResume {
                    HStack {
                        Text("Processing off")
                            .font(.callout)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Resume") { host.setEnabled(true) }
                            .controlSize(.small)
                            .accessibilityLabel("Resume Processing")
                            .accessibilityIdentifier("menu-resume-processing")
                    }
                }
                if let notice, notice.isWarning {
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(notice.message)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("menu-warning-details")
                            if case .captureFailure = notice {
                                Button("Troubleshoot…", action: openSetup)
                                    .controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                    } label: {
                        Label("Audio Issue", systemImage: "exclamationmark.triangle")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    .accessibilityIdentifier("menu-audio-issue")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            divider
        }
    }

    private var appVolume: some View {
        let currentIDs = Set(host.mixerRows.map(\.id))
        return VStack(alignment: .leading, spacing: 0) {
            Text("Applications")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            if mixerRows.isEmpty {
                Text("Play audio to see apps here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(mixerRows) { row in
                            HostMixerRow(host: host, row: row, compact: true)
                                .disabled(!currentIDs.contains(row.id))
                        }
                    }
                }
                .frame(height: CGFloat(min(mixerRows.count, 6)) * HostAppearance.volumeSliderHeight)
                .accessibilityIdentifier("menu-app-mixer-list")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { mixerRows = host.mixerRows.filter(\.isRecent) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let window = notification.object as? NSWindow,
                  HostWindowLifecycle.isMenuBarPopover(window) else { return }
            mixerRows = host.mixerRows.filter(\.isRecent)
        }
        .onReceive(host.$mixerRows, perform: updateMixerRows)
    }

    private var outputVolume: some View {
        let devices = host.connectedOutputDevices
        return HostMixerDisclosure(title: "Output Devices", identifier: "menu-output-volume",
                                   font: .system(size: 12, weight: .semibold), trailingChevron: true) {
            if devices.isEmpty {
                HostOutputVolumeRows(host: host, devices: devices, compact: true)
            } else {
                ScrollView {
                    HostOutputVolumeRows(host: host, devices: devices, compact: true)
                }
                .frame(height: CGFloat(min(devices.count, 5)) * HostAppearance.volumeSliderHeight)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func updateMixerRows(_ rows: [AppMixerRow]) {
        let currentByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let shownIDs = Set(mixerRows.map(\.id))
        mixerRows = mixerRows.map { row in
            currentByID[row.id] ?? row
        } + rows.filter { $0.isRecent && !shownIDs.contains($0.id) }
    }

    private var divider: some View { Divider().padding(.horizontal, 10) }
}

private struct HostMenuAction: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(hovered ? HostAppearance.hover : .clear, in: .rect(cornerRadius: 12))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

extension AnyTransition {
    static var hostPageReveal: Self {
        .modifier(active: HostPageReveal(revealed: false), identity: HostPageReveal(revealed: true))
    }
}

private struct HostPageReveal: ViewModifier {
    let revealed: Bool

    func body(content: Content) -> some View {
        content.scaleEffect(revealed ? 1 : 0.97)
            .blur(radius: revealed ? 0 : 8)
            .opacity(revealed ? 1 : 0)
    }
}

@MainActor
struct HostEditorHeader: View {
    static let height: CGFloat = 44

    @ObservedObject var host: HostController
    let slot: EffectSlot
    let deviceUID: String

    var body: some View {
        let current = host.effectSlot(slot.id, for: deviceUID)
        let bypassed = current?.isBypassed ?? true
        let state = bypassed ? "Off" : "On"
        let actionTitle = bypassed ? "Enable \(slot.name)" : "Bypass \(slot.name)"

        HStack(spacing: 8) {
            Text(slot.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("editor-effect-title")

            Spacer(minLength: 0)

            HostHeaderIconButton(symbol: "power", tint: HostAppearance.powerTint(isOn: !bypassed)) {
                host.setBypass(slot.id, !bypassed, for: deviceUID)
            }
            .disabled(current == nil || current?.migrationIssue != nil)
            .help(actionTitle)
            .accessibilityLabel(actionTitle)
            .accessibilityValue(state)
            .accessibilityIdentifier("editor-bypass-effect")
        }
        .padding(.leading, 14)
        .padding(.trailing, 9)
        .frame(height: Self.height)
        .background(HostAppearance.canvas)
    }
}

@MainActor
struct EffectChain: View {
    private struct Drag {
        let id: UUID
        let startY: CGFloat
        let startScrollY: CGFloat
        var location: CGPoint

        func displacement(at scrollY: CGFloat) -> CGFloat {
            location.y - startY + scrollY - startScrollY
        }
    }

    @ObservedObject var host: HostController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: Drag?
    @State private var liftedID: UUID?
    @State private var escapeMonitor: Any?
    @State private var viewport = CGRect.zero
    @State private var scrollY: CGFloat = 0
    @State private var scrollPosition = ScrollPosition()
    @State private var hover: EffectRow.Hover?

    private let rowHeight = HostAppearance.audioRowHeight
    private var slots: [EffectSlot] { host.editingSlots }
    private var chainHeight: CGFloat { CGFloat(slots.count) * rowHeight }
    private var spring: Animation? { reduceMotion ? nil : .interactiveSpring(duration: 0.24, extraBounce: 0) }

    var body: some View {
        let source = drag.flatMap { active in slots.firstIndex { $0.id == active.id } }
        let target = source.flatMap { index in drag.map { insertionIndex(for: $0, from: index) } }
        ScrollView {
            ZStack(alignment: .top) {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    let isDragged = drag?.id == slot.id
                    EffectRow(
                        slot: slot,
                        issue: host.editingSlotIssues[slot.id],
                        isLifted: isDragged && !reduceMotion,
                        isFirst: index == 0,
                        hasDivider: index != slots.count - 1,
                        canMoveUp: index > 0,
                        canMoveDown: index < slots.count - 1,
                        openEditor: { host.openEditingEditor(slot.id) },
                        toggleBypass: { host.setEditingBypass(slot.id, !slot.isBypassed) },
                        remove: { host.removeEditing(slot.id) },
                        move: { distance in withAnimation(spring) { move(from: index, to: index + distance) } },
                        startDrag: { start, location in startDrag(slot.id, from: start, at: location) },
                        updateDrag: { drag?.location = $0 },
                        endDrag: endDrag,
                        canDrag: slots.count > 1,
                        hover: $hover
                    )
                    .offset(y: rowPosition(index, source: source, target: target))
                    .zIndex(liftedID == slot.id ? 1 : 0)
                    .animation(isDragged ? nil : spring, value: target)
                }
                if reduceMotion, let source, let target, target != source {
                    let boundary = target > source ? target + 1 : target
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(height: 2)
                        .padding(.horizontal, 6)
                        .offset(y: min(chainHeight - 2, max(0, CGFloat(boundary) * rowHeight - 1)))
                        .zIndex(2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: chainHeight, alignment: .top)
            .background(HostAppearance.raised, in: .rect(cornerRadius: HostAppearance.cornerRadius))
        }
        .defaultScrollAnchor(.top)
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.visibleRect.minY }) { _, y in
            scrollY = y
            hover = nil
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { viewport = $0 }
        .task(id: scrollStep) { await scrollWhileDragging(step: scrollStep) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            hover = nil
            finishDrag()
        }
        .onDisappear { removeEscapeMonitor() }
        .accessibilityIdentifier("effect-chain")
    }

    private func rowPosition(_ index: Int, source: Int?, target: Int?) -> CGFloat {
        let initial = CGFloat(index) * rowHeight
        guard !reduceMotion, let drag, let source, let target else { return initial }
        if index == source { return initial + drag.displacement(at: scrollY) }
        if source < index, index <= target { return initial - rowHeight }
        if target <= index, index < source { return initial + rowHeight }
        return initial
    }

    private func insertionIndex(for drag: Drag, from source: Int) -> Int {
        let rowsMoved = Int((drag.displacement(at: scrollY) / rowHeight).rounded())
        return min(slots.count - 1, max(0, source + rowsMoved))
    }

    private var scrollStep: CGFloat {
        guard let drag, viewport.contains(drag.location) else { return 0 }
        if drag.location.y < viewport.minY + 28, scrollY > 0 { return -6 }
        if drag.location.y > viewport.maxY - 28, scrollY < chainHeight - viewport.height { return 6 }
        return 0
    }

    private func scrollWhileDragging(step: CGFloat) async {
        guard step != 0 else { return }
        while !Task.isCancelled, drag != nil {
            scrollPosition.scrollTo(y: min(max(0, scrollY + step), max(0, chainHeight - viewport.height)))
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private func startDrag(_ id: UUID, from start: CGPoint, at location: CGPoint) {
        drag = Drag(id: id, startY: start.y, startScrollY: scrollY, location: location)
        liftedID = reduceMotion ? nil : id
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            finishDrag()
            return nil
        }
    }

    private func endDrag(at location: CGPoint) {
        guard var active = drag,
              viewport.contains(location),
              let source = slots.firstIndex(where: { $0.id == active.id }) else {
            finishDrag()
            return
        }
        active.location = location
        finishDrag(to: insertionIndex(for: active, from: source))
    }

    private func finishDrag(to destination: Int? = nil) {
        guard let active = drag else { return }
        removeEscapeMonitor()
        withAnimation(spring) {
            drag = nil
            if let destination, let source = slots.firstIndex(where: { $0.id == active.id }) {
                move(from: source, to: destination)
            }
        } completion: {
            if drag == nil, liftedID == active.id { liftedID = nil }
        }
    }

    private func removeEscapeMonitor() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    private func move(from source: Int, to destination: Int) {
        guard source != destination, slots.indices.contains(destination) else { return }
        host.moveEditing(from: IndexSet(integer: source), to: destination > source ? destination + 1 : destination)
    }
}

private struct HostActionAppearance: ViewModifier {
    static let size: CGFloat = 32

    let hovered: Bool
    let focused: Bool
    var compact = false

    func body(content: Content) -> some View {
        content
            .frame(width: compact ? 22 : Self.size, height: compact ? 24 : Self.size)
            .background(hovered && !compact ? HostAppearance.hover : .clear, in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(focused ? Color.accentColor : .clear, lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .contentShape(.rect)
    }
}

@MainActor
private struct EffectRow: View {
    enum Target: Hashable { case card, power, actions, issue }

    struct Hover: Equatable {
        let slotID: UUID
        let target: Target
    }

    let slot: EffectSlot
    let issue: String?
    let isLifted: Bool
    let isFirst: Bool
    let hasDivider: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let openEditor: () -> Void
    let toggleBypass: () -> Void
    let remove: () -> Void
    let move: (Int) -> Void
    let startDrag: (CGPoint, CGPoint) -> Void
    let updateDrag: (CGPoint) -> Void
    let endDrag: (CGPoint) -> Void
    let canDrag: Bool
    @Binding var hover: Hover?
    @FocusState private var focus: Target?

    private let actionSpacing: CGFloat = 2
    private let actionInset: CGFloat = 8
    private var hovered: Target? { hover?.slotID == slot.id ? hover?.target : nil }
    private var hoverShape: UnevenRoundedRectangle {
        let top = isFirst ? HostAppearance.cornerRadius : 0
        let bottom = hasDivider ? 0 : HostAppearance.cornerRadius
        return UnevenRoundedRectangle(
            topLeadingRadius: top, bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom, topTrailingRadius: top
        )
    }
    private var showsPower: Bool { slot.migrationIssue == nil }
    private var actionsWidth: CGFloat {
        let count = CGFloat(1 + (showsPower ? 1 : 0) + (issue != nil ? 1 : 0))
        return count * HostActionAppearance.size + (count - 1) * actionSpacing + actionInset
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            Button(action: openEditor) {
                HStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 25, height: 32)
                        .accessibilityHidden(true)
                    labels
                }
                .padding(.leading, 12)
                .padding(.trailing, actionsWidth + 12)
                .frame(maxWidth: .infinity, minHeight: HostAppearance.audioRowHeight, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .focused($focus, equals: .card)
            .focusEffectDisabled()
            .help("Open \(slot.name) controls")
            .accessibilityLabel("Open \(slot.name) controls")
            .accessibilityValue(slot.isBypassed ? "Bypassed" : "Enabled")
            .accessibilityIdentifier("open-editor")
            .overlay {
                EffectCardPointer(
                    click: openEditor, start: startDrag, move: updateDrag, end: endDrag,
                    canDrag: canDrag, hover: updateHover
                )
                .accessibilityHidden(true)
            }

            HStack(spacing: actionSpacing) {
                if let issue {
                    HostNoticeButton(notice: .warning(issue))
                        .accessibilityLabel("Issue with \(slot.name)")
                        .accessibilityIdentifier("effect-issue")
                        .frame(width: HostActionAppearance.size)
                }
                if showsPower { power }
                moreActions
            }
            .padding(.trailing, actionInset)
        }
        .frame(height: HostAppearance.audioRowHeight)
        .background {
            if isLifted {
                HostAppearance.raised
                HostAppearance.hover
            } else if hovered == .card {
                hoverShape.fill(HostAppearance.hover.opacity(0.55))
            }
        }
        .overlay(alignment: .bottom) {
            if hasDivider, !isLifted { Divider().padding(.leading, 46).allowsHitTesting(false) }
        }
        .clipShape(.rect(cornerRadius: isLifted ? HostAppearance.cornerRadius : 0))
        .shadow(color: isLifted ? .black.opacity(0.35) : .clear, radius: 9, y: 4)
        .overlay {
            RoundedRectangle(cornerRadius: HostAppearance.cornerRadius)
                .strokeBorder(focus == .card ? Color.accentColor : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
    }

    private var power: some View {
        let title = slot.isBypassed ? "Enable \(slot.name)" : "Bypass \(slot.name)"
        return Button(action: toggleBypass) {
            Image(systemName: "power")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HostAppearance.powerTint(isOn: !slot.isBypassed))
                .modifier(HostActionAppearance(hovered: hovered == .power, focused: focus == .power))
        }
        .buttonStyle(.plain)
        .focused($focus, equals: .power)
        .focusEffectDisabled()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(slot.isBypassed ? "Off" : "On")
        .accessibilityIdentifier("bypass-effect")
    }

    private var moreActions: some View {
        HostActionMenuButton(title: "More actions for \(slot.name)", groups: [
            [
                .init(title: "Move Up", isEnabled: canMoveUp) { move(-1) },
                .init(title: "Move Down", isEnabled: canMoveDown) { move(1) },
            ],
            [.init(title: "Remove Effect", isDestructive: true, action: remove)],
        ], hovered: hovered == .actions, focused: focus == .actions)
        .focused($focus, equals: .actions)
        .accessibilityIdentifier("effect-actions")
    }

    private func updateHover(_ point: CGPoint?, width: CGFloat) {
        guard let point else {
            if hover?.slotID == slot.id { hover = nil }
            return
        }
        let size = HostActionAppearance.size
        let step = size + actionSpacing
        let x = width - actionInset - point.x
        let targets: [Target] = [.actions] + (showsPower ? [.power] : []) + (issue == nil ? [] : [.issue])
        let control = abs(point.y - HostAppearance.audioRowHeight / 2) <= size / 2
            ? targets.enumerated().first { (step * CGFloat($0.offset)..<(step * CGFloat($0.offset) + size)).contains(x) }?.element
            : nil
        hover = Hover(slotID: slot.id, target: control ?? .card)
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(slot.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(slot.isBypassed ? Color.secondary : Color.primary)
                    .lineLimit(1)
                if slot.isBypassed { EffectBypassIcon() }
            }
            if !slot.manufacturer.isEmpty {
                Text(slot.manufacturer)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct EffectBypassIcon: View {
    private let slash = Path { path in
        path.move(to: CGPoint(x: 2, y: 1))
        path.addLine(to: CGPoint(x: 13, y: 13))
    }

    var body: some View {
        Image(systemName: "slider.horizontal.3")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 15, height: 14)
            .overlay {
                slash.stroke(.black, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .overlay {
                slash.stroke(Color.secondary, style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            }
            .accessibilityHidden(true)
    }
}

@MainActor
private struct HostActionMenuButton: View {
    struct Item {
        let title: String
        var isEnabled = true
        var isDestructive = false
        let action: () -> Void
    }

    let title: String
    let groups: [[Item]]
    let hovered: Bool
    let focused: Bool
    var compact = false

    @State private var anchor = NSView(frame: .zero)

    var body: some View {
        Button(action: showMenu) {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(compact && !hovered ? Color.secondary : .primary)
                .modifier(HostActionAppearance(hovered: hovered, focused: focused, compact: compact))
        }
        .buttonStyle(.plain)
        .background {
            MenuAnchor(view: anchor)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .focusEffectDisabled()
        .help(title)
        .accessibilityLabel(title)
    }

    private func showMenu() {
        guard anchor.window != nil else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let targets = groups.map { $0.map(MenuAction.init) }
        for (index, group) in targets.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            for target in group { menu.addItem(target.makeItem()) }
        }

        let bottom = anchor.isFlipped ? anchor.bounds.maxY : anchor.bounds.minY
        withExtendedLifetime(targets) {
            _ = menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bottom), in: anchor)
        }
    }

    private struct MenuAnchor: NSViewRepresentable {
        let view: NSView

        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    private final class MenuAction: NSObject {
        let item: Item

        init(_ item: Item) {
            self.item = item
        }

        func makeItem() -> NSMenuItem {
            let menuItem = NSMenuItem(title: item.title, action: #selector(invoke), keyEquivalent: "")
            menuItem.target = self
            menuItem.isEnabled = item.isEnabled
            if item.isDestructive {
                menuItem.attributedTitle = NSAttributedString(string: item.title, attributes: [.foregroundColor: NSColor.systemRed])
            }
            return menuItem
        }

        @objc private func invoke() { item.action() }
    }
}

private struct EffectCardPointer: NSViewRepresentable {
    let click: () -> Void
    let start: (CGPoint, CGPoint) -> Void
    let move: (CGPoint) -> Void
    let end: (CGPoint) -> Void
    let canDrag: Bool
    let hover: (CGPoint?, CGFloat) -> Void

    func makeNSView(context: Context) -> PointerView { PointerView() }

    func updateNSView(_ view: PointerView, context: Context) {
        view.input = self
    }

    // Keep pointer tracking separate from the SwiftUI button so AppKit can deliver Escape during a drag.
    final class PointerView: NSView {
        var input: EffectCardPointer?
        private var press: CGPoint?
        private var dragging = false
        private var pointerTracking: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let pointerTracking { removeTrackingArea(pointerTracking) }
            let tracking = NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved],
                owner: self, userInfo: nil
            )
            addTrackingArea(tracking)
            pointerTracking = tracking
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

        override func mouseExited(with event: NSEvent) {
            input?.hover(nil, bounds.width)
        }

        override func mouseMoved(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            input?.hover(visibleRect.contains(point) ? point : nil, bounds.width)
        }

        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            press = location(event)
            dragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let input, let press else { return }
            let current = location(event)
            if dragging {
                input.move(current)
            } else if input.canDrag, hypot(current.x - press.x, current.y - press.y) >= 5 {
                dragging = true
                input.start(press, current)
            }
        }

        override func mouseUp(with event: NSEvent) {
            guard let press else { return }
            let current = location(event)
            self.press = nil
            if dragging {
                dragging = false
                input?.end(current)
            } else if hypot(current.x - press.x, current.y - press.y) < 5,
                      bounds.contains(convert(event.locationInWindow, from: nil)) {
                input?.click()
            }
        }

        private func location(_ event: NSEvent) -> CGPoint {
            guard let content = window?.contentView else { return .zero }
            let point = content.convert(event.locationInWindow, from: nil)
            return CGPoint(x: point.x, y: content.isFlipped ? point.y : content.bounds.height - point.y)
        }
    }
}

struct EffectPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var host: HostController
    var allowsMultiple = false
    @State private var search = ""
    @State private var selectedPublisher: String?
    @State private var addedCount = 0
    @FocusState private var searchFocused: Bool
    let add: (EffectComponent) -> Bool

    private var publishers: [String] {
        Set(host.components.map(\.manufacturer))
            .filter { !$0.isEmpty }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var filteredComponents: [EffectComponent] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = host.components.filter { component in
            (selectedPublisher == nil || component.manufacturer == selectedPublisher)
                && (query.isEmpty || "\(component.manufacturer) \(component.name)".localizedStandardContains(query))
        }
        guard selectedPublisher == nil else { return matches }
        return matches.filter { $0.manufacturer == "Airwave" } + matches.filter { $0.manufacturer != "Airwave" }
    }

    var body: some View {
        let matches = filteredComponents
        VStack(alignment: .leading, spacing: 14) {
            Text(allowsMultiple ? "Add Effects" : "Add Effect")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Search Audio Units", text: $search)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .accessibilityIdentifier("effect-search")
                        .onSubmit {
                            if matches.count == 1, let component = matches.first {
                                addEffect(component)
                            }
                        }
                }
                .padding(8)
                .background(HostAppearance.raised, in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)) }

                Picker("Publisher", selection: $selectedPublisher) {
                    Text("All Publishers").tag(nil as String?)
                    ForEach(publishers, id: \.self) { publisher in
                        Text(publisher).tag(Optional(publisher))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 136)
                .accessibilityIdentifier("effect-publisher")
            }

            results(matches)

            HStack {
                Button("Rescan", action: host.rescan)
                Spacer()
                if allowsMultiple && addedCount > 0 {
                    Text("\(addedCount) added")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button(allowsMultiple ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 450, height: 380)
        .background(HostAppearance.canvas)
        .onAppear { searchFocused = true }
        .onChange(of: publishers) { _, publishers in
            if let selectedPublisher, !publishers.contains(selectedPublisher) {
                self.selectedPublisher = nil
            }
        }
    }

    private func addEffect(_ component: EffectComponent) {
        guard add(component) else { return }
        if allowsMultiple {
            addedCount += 1
        } else {
            dismiss()
        }
    }

    private func results(_ components: [EffectComponent]) -> some View {
        Group {
            if components.isEmpty {
                if host.components.isEmpty {
                    HostEmptyState(icon: "puzzlepiece", title: "No compatible Audio Units",
                                   detail: "Install an Audio Unit effect, then rescan.")
                } else {
                    HostEmptyState(icon: "magnifyingglass", title: "No matches",
                                   detail: "Try a different search or publisher.",
                                   action: Button(selectedPublisher == nil ? "Clear Search" : "Clear Filters") {
                                       search = ""
                                       selectedPublisher = nil
                                       searchFocused = true
                                   })
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(components) { component in
                            Button {
                                addEffect(component)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(component.name)
                                            .font(.body.weight(.medium))
                                        if !component.manufacturer.isEmpty {
                                            Text(component.manufacturer)
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "plus")
                                        .foregroundStyle(Color.accentColor)
                                }
                                .padding(8)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Add \(component.name)")
                            Divider()
                        }
                    }
                }
                .id(selectedPublisher)
            }
        }
    }
}
