import SwiftUI

enum HostAppearance {
    static let canvas = Color(white: 17.0 / 255), raised = Color(white: 29.0 / 255)
}
extension View {
    func controlTitle(_ title: String) -> some View { help(title).accessibilityLabel(title) }
    fileprivate func controlTarget(width: CGFloat? = nil, toolbar: Bool = true) -> some View {
        let size: CGFloat = toolbar ? 34 : 32
        return frame(width: width ?? size, height: size)
            .modifier(HoverFill(opacity: toolbar ? 0.16 : 0.08, radius: toolbar ? 8 : 6))
            .padding(toolbar ? 5 : 0).contentShape(.rect)
    }
    func audioScroll() -> some View {
        contentMargins(.bottom, 24, for: .scrollContent)
            .clipShape(.rect(topLeadingRadius: 8, topTrailingRadius: 8))
    }
    func hostPanel() -> some View { background(HostAppearance.raised, in: .rect(cornerRadius: 8)) }
}

private struct HoverFill: ViewModifier {
    var selected = false
    var opacity = 0.08
    var radius: CGFloat = 8
    @State private var hovered = false
    func body(content: Content) -> some View {
        content.background(selected ? HostAppearance.raised : .white.opacity(hovered ? opacity : 0),
                           in: .rect(cornerRadius: radius))
            .contentShape(.rect).onHover { hovered = $0 }
    }
}

private struct SetupReveal: ViewModifier {
    let visible: Bool
    func body(content: Content) -> some View {
        content.scaleEffect(visible ? 1 : 0.97).blur(radius: visible ? 0 : 8).opacity(visible ? 1 : 0)
    }
}

private struct FocusRing: ViewModifier {
    var radius: CGFloat = 6
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.focused($focused).focusEffectDisabled().overlay {
            RoundedRectangle(cornerRadius: radius).strokeBorder(focused ? Color.accentColor : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
    }
}

private extension WorkspacePage {
    var tabLabel: (title: String, icon: String, identifier: String) {
        switch self {
        case .mixer: ("Mixer", "slider.vertical.3", "app-mixer")
        case .effects: ("Effects", "slider.horizontal.3", "effects")
        case .settings: ("Settings", "gearshape", "application-settings")
        }
    }
}

struct HostWindow: View {
    static let contentSize = CGSize(width: 720, height: 540)
    @ObservedObject var host: HostController
    @ObservedObject var shell: ShellModel
    @ObservedObject var updates: HostUpdateManager
    let requestQuit: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmsQuit = false
    @State private var showsOutputChannels = false
    var pageFade: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.16) }
    private var setup: Bool { shell.page == .setup }
    private var reveal: AnyTransition {
        reduceMotion ? .opacity : .modifier(active: SetupReveal(visible: false), identity: SetupReveal(visible: true))
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 24).padding(.top, 14).padding(.bottom, 12)
            ZStack(alignment: .top) {
                if case .workspace(let page) = shell.page {
                    workspace(page).transition(reveal)
                } else {
                    setupView.transition(reveal)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: Self.contentSize.width, height: Self.contentSize.height)
        .background(HostAppearance.canvas.ignoresSafeArea())
        .clipped().animation(reduceMotion ? nil : .smooth(duration: 0.3), value: setup)
        .environment(\.colorScheme, .dark).preferredColorScheme(.dark)
        .confirmationDialog("Quit Airwave?", isPresented: $confirmsQuit) {
            Button("Quit Airwave", role: .destructive, action: requestQuit)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Audio processing will stop.") }
    }

    private func workspace(_ page: WorkspacePage) -> some View {
        ZStack(alignment: .topLeading) {
            pageContent(page).id(page).transition(.opacity)
        }
        .animation(pageFade, value: page)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func pageContent(_ page: WorkspacePage) -> some View {
        switch page {
        case .effects: EffectsPage(host: host).padding([.top, .horizontal], 24)
        case .mixer:
            hostPage(title: "Mixer", subtitle: "Set volume and output for individual apps.") {
                ScrollView { Mixer(host: host, compact: false) }.audioScroll().accessibilityIdentifier("app-mixer-list")
            }
            .padding([.top, .horizontal], 24)
        case .settings: settings.padding(24)
        }
    }

    private var header: some View {
        let state = host.isEnabled ? "On" : "Off"
        return HStack(spacing: 0) {
            HStack(spacing: 4) {
                hostBrand()
                if !setup, let notice = host.processingNotice {
                    NoticeButton(notice: notice) {
                        shell.showSetup()
                        shell.setupCheckpoint = .capture
                    }
                    .accessibilityIdentifier("route-status").transition(reveal)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ZStack {
                if setup {
                    setupProgress.transition(reveal)
                } else {
                    HStack(spacing: 4) {
                        ForEach(WorkspacePage.allCases) { tab($0) }
                    }
                    .transition(reveal)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                if !setup {
                    Button { host.setEnabled(!host.isEnabled) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "power")
                            Text(state).font(.subheadline.weight(.semibold)).frame(width: 22, alignment: .leading)
                        }
                        .foregroundStyle(host.isEnabled ? Color.primary : .secondary)
                        .controlTarget(width: 62)
                    }
                    .help(host.isEnabled ? "Bypass all effects and app volume adjustments" : "Resume audio processing")
                    .accessibilityLabel(host.isEnabled ? "Bypass Processing" : "Resume Processing")
                    .accessibilityValue(state).accessibilityIdentifier("global-bypass").transition(reveal)
                }
                if shell.setupCompleted {
                    Button { confirmsQuit = true } label: {
                        Image(systemName: "rectangle.portrait.and.arrow.right").foregroundStyle(.red)
                            .controlTarget()
                    }
                    .controlTitle("Quit Airwave").accessibilityIdentifier("quit-host").transition(reveal)
                }
            }
            .font(.system(size: 14, weight: .medium)).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .buttonStyle(.plain).frame(height: 44)
    }

    private func tab(_ workspacePage: WorkspacePage) -> some View {
        let page = ShellPage.workspace(workspacePage)
        let selected = shell.page == page
        let label = workspacePage.tabLabel
        return Button { shell.page = page } label: {
            Label(label.title, systemImage: label.icon).font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color.primary : .secondary)
                .padding(.horizontal, 12).frame(height: 34).modifier(HoverFill(selected: selected, opacity: 0.036))
        }
        .accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier(label.identifier)
    }

    func preferences(includeOutputChannels: Bool = false) -> some View {
        VStack(spacing: 0) {
            hostSettingsRow(icon: "play.circle.fill", title: "Launch at Login", subtitle: shell.loginItemError,
                            iconColor: shell.loginItemError == nil ? .secondary : .orange) {
                Toggle("Launch at Login", isOn: Binding(get: { shell.launchesAtLogin }, set: shell.setLaunchAtLogin))
                    .accessibilityIdentifier("launch-at-login")
            }
            Divider().padding(.leading, 42)
            hostSettingsRow(icon: "menubar.rectangle", title: "Show in Menu Bar") {
                Toggle("Show in Menu Bar", isOn: $shell.showsMenuBar).accessibilityIdentifier("show-in-menu-bar")
            }
            if includeOutputChannels {
                Divider().padding(.leading, 42)
                Button { showsOutputChannels = true } label: {
                    hostSettingsRow(icon: "speaker.wave.2", title: "Output Channels") {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityIdentifier("output-channels")
            }
        }
        .labelsHidden().toggleStyle(.switch).hostPanel()
    }

    private var settings: some View {
        ZStack(alignment: .topLeading) {
            if showsOutputChannels {
                OutputChannelsPage(host: host) { showsOutputChannels = false }.transition(.opacity)
            } else {
                generalSettings.transition(.opacity)
            }
        }
        .animation(pageFade, value: showsOutputChannels)
        .onDisappear { showsOutputChannels = false }
    }

    private var generalSettings: some View {
        hostPage(title: "Settings") {
            ScrollView {
                VStack(spacing: 16) {
                    preferences(includeOutputChannels: true)
                    VStack(spacing: 0) {
                        Button(action: shell.showSetup) {
                            hostSettingsRow(icon: "wrench.and.screwdriver", title: "Setup & Troubleshooting") {
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Setup & Troubleshooting")
                        .accessibilityIdentifier("setup-troubleshooting")
                        Divider().padding(.leading, 42)
                        hostSettingsRow(icon: "arrow.trianglehead.clockwise.rotate.90", title: "Software Update",
                                        subtitle: updates.statusLabel) {
                            if !updates.isAvailable {
                                Text("Unavailable in this build").font(.callout).foregroundStyle(.secondary)
                            } else if updates.isChecking {
                                ProgressView().controlSize(.small).accessibilityLabel("Checking for updates")
                            } else {
                                Button(updates.actionTitle) { updates.checkForUpdates(background: false) }
                                    .controlSize(.small).disabled(!updates.canCheck).accessibilityIdentifier("check-for-updates")
                            }
                        }
                        Divider().padding(.leading, 42)
                        hostSettingsRow(icon: "info", title: "Version") {
                            Text(updates.installedVersion).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .hostPanel()
                }
                .frame(maxWidth: 520).frame(maxWidth: .infinity).padding(.top, 4)
            }
        }
    }
}

func hostSettingsRow(icon: String, title: String, subtitle: String? = nil, iconColor: Color = .secondary,
                     iconStatus: String? = nil,
                     @ViewBuilder trailing: () -> some View) -> some View {
    let symbol = Image(systemName: icon).font(.system(size: 13)).foregroundStyle(iconColor).frame(width: 20)
    return HStack(spacing: 10) {
        if let iconStatus {
            symbol.controlTitle(iconStatus)
        } else {
            symbol.accessibilityHidden(true)
        }
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 12))
            if let subtitle {
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        Spacer(minLength: 8)
        trailing()
    }
    .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44)
}

private func hostBrand(size: CGFloat = 24) -> some View {
    HStack(spacing: size > 16 ? 12 : 8) {
        Image("AirwaveMark").renderingMode(.template).resizable().frame(width: size, height: size).accessibilityHidden(true)
        Text("Airwave").font(size > 16 ? .headline : .system(size: 13, weight: .semibold))
    }
}

func hostPage(title: String, subtitle: String? = nil, spacing: CGFloat = 14,
              back: (label: String, action: () -> Void)? = nil, @ViewBuilder content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: spacing) {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                if let back {
                    Button(action: back.action) {
                        Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                            .frame(width: 24, height: 24).modifier(HoverFill(radius: 6))
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary).controlTitle(back.label)
                }
                Text(title).font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            if let subtitle {
                Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
}

private extension HostProcessingNotice {
    func details(menu: Bool, troubleshoot: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: menu ? 8 : 10) {
            Text(message).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(menu ? "menu-warning-details" : "notice-details")
            if captureFailure {
                Button("Troubleshoot…", action: troubleshoot).controlSize(menu ? .small : .regular)
                    .accessibilityIdentifier("troubleshoot-capture", isEnabled: !menu)
            }
        }
    }
}

private struct NoticeButton: View {
    let notice: HostProcessingNotice
    var troubleshoot: (() -> Void)?
    @State private var showing = false
    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "exclamationmark.triangle").font(.callout.weight(.medium))
                .foregroundStyle(.orange).frame(width: 26, height: 28).contentShape(.rect)
        }
        .buttonStyle(.borderless).help(notice.message).accessibilityLabel("Audio Issue")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            notice.details(menu: false) {
                showing = false
                troubleshoot?()
            }
            .padding(14).frame(width: 260, alignment: .leading)
        }
    }
}

private extension HostDeviceTarget {
    var resetTitle: String { isConnected ? "Reset Effects" : "Remove Saved Profile" }
    var assignableOutputChannels: Range<Int> {
        (2...16).contains(outputChannelCount) ? 1..<(outputChannelCount + 1) : 1..<1
    }
}

private func emptyState(_ icon: String, _ title: String, _ detail: String? = nil, action: Button<Text>? = nil) -> some View {
    VStack(spacing: 12) {
        Image(systemName: icon).font(.system(size: 30)).foregroundStyle(.secondary).accessibilityHidden(true)
        VStack(spacing: 5) {
            Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center).frame(maxWidth: 290)
        if let action { action.buttonStyle(.bordered).padding(.top, 2) }
    }
    .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
}

private struct EffectsPage: View {
    @ObservedObject var host: HostController
    @State private var liveHovered = false
    @State private var pending: HostDeviceTarget?
    var body: some View {
        let devices = host.outputDevices
        let editing = devices.first { $0.id == host.editingDeviceUID }
        let live = devices.first(where: \.isCurrent)
        let bar = deviceBar(devices, editing, live)
        hostPage(title: "Effects", subtitle: "Build an effect chain for each audio output.") {
            if host.editingSlots.isEmpty {
                Group {
                    if editing != nil {
                        emptyState("slider.horizontal.3", "No effects yet", "Add an Audio Unit to process audio for this output.")
                    } else if devices.isEmpty {
                        emptyState("speaker.slash", "No audio output", "Connect a supported output to add effects.")
                    } else {
                        emptyState("speaker.wave.2", "Choose a device", "Pick an output to edit its effect chain.")
                    }
                }
                .overlay(alignment: .topLeading) { if !devices.isEmpty { bar } }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    if !devices.isEmpty { bar }
                    EffectChain(host: host).id(host.editingDeviceUID).audioScroll()
                }
            }
        }
        .onChange(of: host.editingDeviceUID) { liveHovered = false }
        .confirmationDialog(pending?.resetTitle ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { device in
            Button(device.resetTitle, role: .destructive) {
                if device.isConnected { host.resetEffects(for: device.id) }
                else { host.removeSavedProfile(for: device.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { device in
            Text(device.isConnected ? "This clears the effect chain for \(device.name)." :
                "This removes \(device.name) from Airwave, along with its saved effects and channel settings.")
        }
    }

    private func deviceBar(_ devices: [HostDeviceTarget], _ editing: HostDeviceTarget?, _ live: HostDeviceTarget?) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                deviceMenu(devices, editing, live)
                if let editing { deviceActions(editing) }
            }
            if let editing, !editing.isCurrent, let live {
                Button(action: host.selectCurrentOutputForEditing) {
                    Label("Live Output", systemImage: "arrow.uturn.backward").font(.callout)
                        .foregroundStyle(liveHovered ? Color.primary : .secondary).contentShape(.rect)
                }
                .buttonStyle(.plain).onHover { liveHovered = $0 }.help("Edit the chain for \(live.name)")
                .accessibilityLabel("Edit Live Output").accessibilityHint(live.name).accessibilityIdentifier("live-output")
            }
            Spacer(minLength: 12)
            if let editing { AddEffectButton(host: host, device: editing) }
        }
        .frame(minHeight: 28)
    }

    private func deviceMenu(_ devices: [HostDeviceTarget], _ editing: HostDeviceTarget?, _ live: HostDeviceTarget?) -> some View {
        let name = editing?.name ?? "Choose Device", current = editing?.isCurrent == true
        return Menu {
            ForEach(devices) { device in
                Button { host.selectEditingDevice(device.id) } label: {
                    if device.id == editing?.id { Label(device.name, systemImage: "checkmark") }
                    else if device.isCurrent { Label(device.name, systemImage: "speaker.wave.2") }
                    else { Text(device.name) }
                }
                .accessibilityIdentifier("edit-device.\(device.id)")
            }
        } label: {
            HStack(spacing: 6) {
                if current { Image(systemName: "speaker.wave.2").accessibilityHidden(true) }
                Text(name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
            }
        }
        .fixedSize().help(current ? name : live.map { "Editing \(name). \($0.name) is the live output." } ?? name)
        .accessibilityLabel("Editing audio device").accessibilityValue(current ? "\(name), live output" : editing?.name ?? "")
        .accessibilityIdentifier("current-output")
    }

    private func deviceActions(_ device: HostDeviceTarget) -> some View {
        Actions(name: device.name, compact: true) {
            Button("\(device.resetTitle)…", role: .destructive) { pending = device }
                .disabled(device.isConnected && host.editingSlots.isEmpty)
        }
        .accessibilityIdentifier("device-actions")
    }
}

private struct OutputChannelsPage: View {
    @ObservedObject var host: HostController
    let goBack: () -> Void
    @State private var configuring: HostDeviceTarget?

    var body: some View {
        let devices = host.outputDevices
        hostPage(title: "Output Channels", back: ("Back to Settings", goBack)) {
            if devices.isEmpty {
                emptyState("speaker.slash", "No audio output")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(devices) { device in
                            if device.id != devices.first?.id { Divider().padding(.leading, 42) }
                            deviceRow(device)
                        }
                    }
                    .hostPanel().frame(maxWidth: 520).frame(maxWidth: .infinity).padding(.top, 4)
                }
                .audioScroll()
            }
        }
        .sheet(item: $configuring) { target in
            let pair = target.outputChannels ?? target.preferredOutputChannels ?? .firstPair
            OutputConfiguration(host: host, target: target, left: pair.left, right: pair.right)
        }
    }

    private func deviceRow(_ device: HostDeviceTarget) -> some View {
        let (icon, status): (String, String?) = if !device.isConnected { ("cable.connector.slash", "Disconnected") }
            else if device.isCurrent { ("speaker.wave.2.fill", "Current output") }
            else { ("speaker", nil) }
        return hostSettingsRow(icon: icon, title: device.name, iconStatus: status) {
            if !device.assignableOutputChannels.isEmpty || device.outputChannels != nil {
                Button("Configure…") { configuring = device }
                    .controlSize(.small)
                    .accessibilityLabel("Configure \(device.name)")
                    .accessibilityIdentifier("configure-output.\(device.id)")
            }
        }
    }
}

private struct OutputConfiguration: View {
    @ObservedObject var host: HostController
    let target: HostDeviceTarget
    @Environment(\.dismiss) private var dismiss
    @State var left: Int
    @State var right: Int
    @State private var error: String?
    var body: some View {
        let current = host.outputDevices.first { $0.id == target.id }
        let channels = current?.assignableOutputChannels ?? 1..<1
        let pair = StereoOutputChannels(left: left, right: right)
        let validation: String? = if current?.isConnected != true { "Reconnect this output to choose its channels." }
            else if channels.isEmpty { "This output does not support channel assignment." }
            else if left == right { "Choose different channels for left and right." }
            else if !pair.isInRange(channelCount: channels.count) { "The saved channel pair is unavailable on this output." }
            else { nil }
        VStack(alignment: .leading, spacing: 16) {
            Text("Configure Output").font(.title2.weight(.semibold))
            Text(target.name).foregroundStyle(.secondary)
            Form {
                picker("Left output", $left, channels)
                picker("Right output", $right, channels)
            }
            .disabled(channels.isEmpty)
            if let message = error ?? validation { Text(message).font(.callout).foregroundStyle(.orange) }
            HStack {
                Button("Use macOS Default") { save(nil) }.disabled(current?.outputChannels == nil)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(pair) }.keyboardShortcut(.defaultAction).disabled(validation != nil)
            }
        }
        .padding(20).frame(width: 400).onChange(of: pair) { error = nil }
    }

    private func picker(_ title: String, _ selection: Binding<Int>, _ channels: Range<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach(channels, id: \.self) { Text("Channel \($0)") }
            let saved = selection.wrappedValue
            if !channels.contains(saved) { Text("Channel \(saved) (Unavailable)").tag(saved) }
        }
    }

    private func save(_ pair: StereoOutputChannels?) {
        do {
            try host.configureOutput(for: target.id, channels: pair)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct HostMenuPopover: View {
    @ObservedObject var host: HostController
    @ObservedObject var shell: ShellModel
    let openWindow: (Bool) -> Void
    let quit: () -> Void
    private var divider: some View { Divider().padding(.horizontal, 10) }

    var body: some View {
        let resume = shell.setupCompleted && !host.isEnabled, notice = host.processingNotice
        VStack(alignment: .leading, spacing: 0) {
            hostBrand(size: 16).padding(.horizontal, 14).padding(.vertical, 12)
            divider
            if resume || notice != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if resume {
                        HStack {
                            Text("Processing off").foregroundStyle(.orange)
                            Spacer()
                            Button("Resume") { host.setEnabled(true) }.controlSize(.small)
                                .accessibilityLabel("Resume Processing").accessibilityIdentifier("menu-resume-processing")
                        }
                    }
                    if let notice {
                        DisclosureGroup {
                            notice.details(menu: true) { openWindow(true) }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                        } label: {
                            Label("Audio Issue", systemImage: "exclamationmark.triangle").fontWeight(.medium).foregroundStyle(.orange)
                        }
                        .accessibilityIdentifier("menu-audio-issue")
                    }
                }
                .font(.callout).padding(.horizontal, 12).padding(.vertical, 8)
                divider
            }
            if shell.setupCompleted {
                Mixer(host: host, compact: true)
                divider
            }
            VStack(spacing: 2) {
                if !shell.setupCompleted { action("Complete Set Up…") { openWindow(true) } }
                action("Settings…") { openWindow(false) }
            }
            .padding(.vertical, 4)
            divider
            action("Quit Airwave", quit).padding(.vertical, 4)
        }
        .frame(width: shell.setupCompleted ? 340 : 280).padding(.horizontal, 6).padding(.vertical, 4)
        .environment(\.colorScheme, .dark).background(HostAppearance.canvas)
    }

    private func action(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 6).modifier(HoverFill(radius: 12))
        }
        .buttonStyle(.plain)
    }
}

private struct Mixer: View {
    @ObservedObject var host: HostController
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var menuRows: [AppMixerRow] = []
    private let menuHeading = Font.system(size: 12, weight: .semibold)

    var body: some View {
        let recent = host.mixerRows.filter(\.isRecent)
        let visible = compact ? menuRows : recent
        let saved = host.mixerRows.filter { $0.isAdjusted && !$0.isRecent }
        VStack(alignment: .leading, spacing: compact ? 0 : 14) {
            if compact {
                Text("Applications").font(menuHeading).accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
            } else { heading("Applications") }
            if visible.isEmpty {
                Text("Play audio to see apps here.").font(compact ? .caption : .callout).foregroundStyle(.secondary)
                    .padding(.horizontal, compact ? 12 : 0).padding(.vertical, compact ? 8 : 0)
            } else {
                rows(visible) { row in
                    app(row).disabled(compact && !host.mixerRows.contains { $0.id == row.id })
                }
            }
            if compact {
                disclosure("Output Devices", id: "menu-output-volume") { outputs }
                    .padding(.horizontal, 12).padding(.vertical, 6)
            } else {
                if !saved.isEmpty {
                    disclosure("Saved Adjustments", id: "saved-adjustments") { rows(saved, content: app) }
                }
                heading("Output Devices").padding(.top, 6)
                outputs
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { if compact { menuRows = recent } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            if compact, (event.object as? NSWindow)?.isMenuBarPopover == true { menuRows = recent }
        }
        .onChange(of: host.mixerRows) { _, rows in
            guard compact else { return }
            // Keep sliders under the pointer until the menu closes, even if an app stops playing.
            let current = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            let shown = Set(menuRows.map(\.id))
            menuRows = menuRows.map { current[$0.id] ?? $0 } + rows.filter { $0.isRecent && !shown.contains($0.id) }
        }
    }

    private func heading(_ title: String) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1).accessibilityHidden(true)
        }
        .frame(minHeight: 28)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 10).foregroundStyle(.secondary).accessibilityHidden(true)
    }

    private func disclosure(_ title: String, id: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    if !compact { chevron }
                    Text(title).font(compact ? menuHeading : .callout.weight(.medium))
                    Spacer(minLength: 0)
                    if compact { chevron }
                }
                .frame(minHeight: 20).contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityValue(expanded ? "Expanded" : "Collapsed").accessibilityIdentifier(id)
            if expanded { content().transition(.opacity) }
        }
    }

    @ViewBuilder private var outputs: some View {
        let devices = host.connectedOutputDevices
        if devices.isEmpty {
            Text("No connected outputs.").font(compact ? .caption : .callout).foregroundStyle(.secondary)
        } else { rows(devices, outputs: true, content: output) }
    }

    @ViewBuilder private func rows<Item: Identifiable, Row: View>(
        _ items: [Item], outputs: Bool = false, content: @escaping (Item) -> Row) -> some View {
        let list = LazyVStack(spacing: 0) {
            ForEach(items) { item in
                content(item).padding(.horizontal, compact && outputs ? 0 : 12)
                    .frame(height: compact ? 40 : 52)
                    .overlay(alignment: .bottom) {
                        if !compact, outputs, item.id != items.last?.id { Divider().padding(.leading, 12) }
                    }
                if !compact, !outputs, item.id != items.last?.id { Divider().padding(.leading, 42) }
            }
        }
        if compact {
            ScrollView { list }.frame(height: CGFloat(min(outputs ? 5 : 6, items.count)) * 40)
                .accessibilityIdentifier("menu-app-mixer-list", isEnabled: !outputs)
        } else { list.hostPanel() }
    }

    private func output(_ device: HostDeviceTarget) -> some View {
        HStack(spacing: 8) {
            Text(device.name).font(.system(size: 12)).lineLimit(1).help(device.name).frame(width: compact ? 134 : 184, alignment: .leading)
            if let volume = host.outputVolumes[device.id] {
                let level = Binding(get: { host.outputVolumes[device.id] ?? volume },
                                    set: { host.setOutputVolume($0, for: device.id) })
                HostVolumeSlider(value: level, maximum: 1, label: "\(device.name) volume",
                                 identifier: "output-volume.\(device.id)")
                    .frame(height: 40)
                    .help(device.isCurrent ? "Your Mac’s volume keys control this output." : device.name)
            } else {
                Spacer()
                Text("Volume unavailable").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func app(_ row: AppMixerRow) -> some View {
        HStack(spacing: 8) {
            Group {
                if let icon = row.icon { Image(nsImage: icon).resizable().scaledToFit() }
                else { Image(systemName: "app").foregroundStyle(.secondary) }
            }
            .frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).font(.system(size: 12)).lineLimit(1).help(row.name).accessibilityIdentifier("app-mixer-name.\(row.id)")
                if !compact { outputMenu(row) }
            }
            .frame(width: compact ? 106 : 156, alignment: .leading)
            let level = Binding(get: { host.mixerRows.first(where: { $0.id == row.id })?.volume ?? row.volume },
                                set: { level in host.updateMixer { $0.setVolume(level, for: row.id) } })
            HostVolumeSlider(value: level, maximum: 100, label: "\(row.name) volume",
                             identifier: "app-mixer-volume.\(row.id)", isMuted: row.isMuted)
                .frame(height: 40)
            Button { host.updateMixer { $0.setMuted(!row.isMuted, for: row.id) } } label: {
                Image(systemName: row.isMuted ? "speaker.slash" : "speaker.wave.2")
                    .foregroundStyle(row.isMuted ? Color.accentColor : .primary).frame(width: 30, height: 28).contentShape(.rect)
            }
            .buttonStyle(.plain).controlTitle(row.isMuted ? "Unmute \(row.name)" : "Mute \(row.name)")
            .accessibilityIdentifier("app-mixer-mute.\(row.id)")
        }
        .contentShape(.rect)
        .contextMenu {
            if !compact, row.isAdjusted, !row.isRecent {
                Button("Clear Saved Adjustment") { host.updateMixer { $0.reset(row.id) } }
            }
        }
    }

    private func outputMenu(_ row: AppMixerRow) -> some View {
        let devices = host.connectedOutputDevices.filter(\.canRouteApps)
        let pinned = devices.first { $0.id == row.output?.uid }
        let fallback = host.appOutputFallback(for: row)
        let selected = pinned?.name ?? row.output?.name ?? "Follow System Output"
        let title = fallback.map { "Using \($0)" } ?? selected
        let selection = Binding(get: { row.output?.uid }, set: { host.setAppOutput($0, for: row.id) })
        return Menu {
            Picker("Output", selection: selection) {
                Text("Follow System Output").tag(nil as String?)
                if let pin = row.output, pinned == nil { Text("\(pin.name) (Unavailable)").tag(Optional(pin.uid)).disabled(true) }
                ForEach(devices) { Text($0.name).tag(Optional($0.id)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 4) {
                Text(title).font(.caption).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(.secondary).contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
        .help(fallback.map { "Pinned to \(selected). Using \($0)." } ?? title)
        .accessibilityLabel("\(row.name) output").accessibilityValue(title).accessibilityIdentifier("app-mixer-output.\(row.id)")
    }
}

struct HostEditorHeader: View {
    static let height: CGFloat = 44
    @ObservedObject var host: HostController
    let slot: EffectSlot, deviceUID: String
    var body: some View {
        let current = host.effectSlot(slot.id, for: deviceUID)
        HStack(spacing: 8) {
            Text(slot.name).font(.system(size: 15, weight: .semibold)).lineLimit(1).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("editor-effect-title")
            Spacer(minLength: 0)
            bypassButton(current ?? slot, editor: true) { host.setBypass(slot.id, $0, for: deviceUID) }
                .disabled(current == nil || current?.migrationIssue != nil).accessibilityIdentifier("editor-bypass-effect")
        }
        .padding(.leading, 14).padding(.trailing, 9).frame(height: Self.height).background(HostAppearance.canvas)
    }
}

private func bypassButton(_ slot: EffectSlot, editor: Bool = false, set: @escaping (Bool) -> Void) -> some View {
    Button { set(!slot.isBypassed) } label: {
        Image(systemName: "power").font(.system(size: editor ? 14 : 12, weight: .medium))
            .foregroundStyle(slot.isBypassed ? Color.secondary : .primary)
            .controlTarget(toolbar: editor)
    }
    .buttonStyle(.plain).controlTitle(slot.isBypassed ? "Enable \(slot.name)" : "Bypass \(slot.name)")
    .accessibilityValue(slot.isBypassed ? "Off" : "On")
}

private func effectTitle(_ name: String, _ manufacturer: String, bypassed: Bool? = nil) -> some View {
    VStack(alignment: .leading, spacing: bypassed == nil ? 2 : 3) {
        if let bypassed {
            HStack(spacing: 6) {
                Text(name).font(.system(size: 12, weight: .semibold)).foregroundStyle(bypassed ? Color.secondary : .primary)
                if bypassed { effectBypassIcon() }
            }
        } else { Text(name).font(.body.weight(.medium)) }
        if !manufacturer.isEmpty { Text(manufacturer).font(.system(size: 11)).foregroundStyle(.secondary) }
    }
}

private func effectBypassIcon() -> some View {
    let slash = Path { $0.addLines([CGPoint(x: 2, y: 1), CGPoint(x: 13, y: 13)]) }
    return Image(systemName: "slider.horizontal.3").font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary).frame(width: 15, height: 14)
        .overlay { slash.stroke(.black, style: StrokeStyle(lineWidth: 3, lineCap: .round)).blendMode(.destinationOut) }
        .compositingGroup()
        .overlay { slash.stroke(Color.secondary, style: StrokeStyle(lineWidth: 1.15, lineCap: .round)) }
        .accessibilityHidden(true)
}

struct EffectChain: View {
    @ObservedObject var host: HostController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: (id: UUID, startY: CGFloat, pointer: CGPoint, monitor: Any?)?
    @State private var liftedID: UUID?
    @State private var viewport = CGRect.zero
    @State private var scrollY: CGFloat = 0
    @State private var position = ScrollPosition()
    private let height: CGFloat = 52
    private var slots: [EffectSlot] { host.editingSlots }
    private var offset: CGFloat { drag.map { $0.pointer.y + scrollY - $0.startY } ?? 0 }
    private var spring: Animation? { reduceMotion ? nil : .interactiveSpring(duration: 0.24) }
    private var chainHeight: CGFloat { CGFloat(slots.count) * height }
    private var limit: CGFloat { max(0, chainHeight - viewport.height) }
    private var move: (source: Int, target: Int)? {
        guard let drag, let source = slots.firstIndex(where: { $0.id == drag.id }) else { return nil }
        return (source, min(slots.count - 1, max(0, source + Int((offset / height).rounded()))))
    }

    private var scrollStep: CGFloat {
        guard let pointer = drag?.pointer, viewport.contains(pointer) else { return 0 }
        if pointer.y < viewport.minY + 28, scrollY > 0 { return -6 }
        if pointer.y > viewport.maxY - 28, scrollY < limit { return 6 }
        return 0
    }

    var body: some View {
        let issues = host.editingSlotIssues, preview = move
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    let lifted = drag?.id == slot.id && !reduceMotion
                    card(slot, index, issues[slot.id]).frame(height: height)
                        .background(lifted ? Color(white: 0.2) : .clear, in: .rect(cornerRadius: 8))
                        .overlay(alignment: .bottom) {
                            if !lifted, index + 1 < slots.count { Divider().padding(.leading, 46).allowsHitTesting(false) }
                        }
                        .shadow(color: lifted ? .black.opacity(0.35) : .clear, radius: 9, y: 4)
                        .offset(y: displacement(index, preview)).zIndex(liftedID == slot.id ? 1 : 0)
                        .animation(lifted ? nil : spring, value: preview?.target)
                }
            }
            .hostPanel()
            .overlay(alignment: .top) {
                if reduceMotion, let (source, target) = preview, source != target {
                    let boundary = CGFloat(target > source ? target + 1 : target) * height
                    Capsule().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 6)
                        .offset(y: min(chainHeight - 2, max(0, boundary - 1))).zIndex(2)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .defaultScrollAnchor(.top).scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.visibleRect.minY }) { _, y in scrollY = y }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { viewport = $0 }
        .task(id: scrollStep) {
            while !Task.isCancelled, scrollStep != 0 {
                position.scrollTo(y: min(limit, max(0, scrollY + scrollStep)))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in endDrag() }
        .onDisappear { endDrag() }.accessibilityIdentifier("effect-chain")
    }

    private func displacement(_ index: Int, _ preview: (Int, Int)?) -> CGFloat {
        guard !reduceMotion, let (source, target) = preview else { return 0 }
        if index == source { return offset }
        if source < index, index <= target { return -height }
        if target <= index, index < source { return height }
        return 0
    }

    private func card(_ slot: EffectSlot, _ index: Int, _ issue: String?) -> some View {
        let actionsWidth: CGFloat = 32 + (slot.migrationIssue == nil ? 34 : 0) + (issue == nil ? 0 : 34)
        let openEditor = { host.openEditingEditor(slot.id) }
        return ZStack(alignment: .trailing) {
            Button(action: openEditor) {
                HStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary).frame(width: 25, height: 32).accessibilityHidden(true)
                    effectTitle(slot.name, slot.manufacturer, bypassed: slot.isBypassed)
                }
                .lineLimit(1).padding(.leading, 12).padding(.trailing, actionsWidth + 20)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading).contentShape(.rect)
            }
            .buttonStyle(.plain).modifier(FocusRing(radius: 8))
            .modifier(HoverFill(opacity: drag == nil ? 0.044 : 0)).controlTitle("Open \(slot.name) controls")
            .accessibilityValue(slot.isBypassed ? "Bypassed" : "Enabled").accessibilityIdentifier("open-editor")
            .overlay {
                CardPointer(click: openEditor, start: { start(slot.id, $0, $1) }, move: { drag?.pointer = $0 }, end: endDrag)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 2) {
                if let issue {
                    NoticeButton(notice: .init(message: issue)).frame(width: 32)
                        .accessibilityLabel("Issue with \(slot.name)").accessibilityIdentifier("effect-issue")
                }
                if slot.migrationIssue == nil {
                    bypassButton(slot) { host.setEditingBypass(slot.id, $0) }
                        .modifier(FocusRing()).accessibilityIdentifier("bypass-effect")
                }
                Actions(name: slot.name) {
                    Button("Move Up") { withAnimation(spring) { host.moveEditing(from: [index], to: index - 1) } }
                        .disabled(index == 0)
                    Button("Move Down") { withAnimation(spring) { host.moveEditing(from: [index], to: index + 2) } }
                        .disabled(index + 1 == slots.count)
                    Divider()
                    Button("Remove Effect", role: .destructive) { host.removeEditing(slot.id) }
                }
                .accessibilityIdentifier("effect-actions")
            }
            .padding(.trailing, 8)
        }
    }

    private func start(_ id: UUID, _ y: CGFloat, _ point: CGPoint) {
        guard slots.count > 1 else { return }
        liftedID = reduceMotion ? nil : id
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            endDrag()
            return nil
        }
        drag = (id, y + scrollY, point, monitor)
    }

    private func endDrag(at point: CGPoint? = nil) {
        guard let id = drag?.id else { return }
        if let monitor = drag?.monitor { NSEvent.removeMonitor(monitor) }
        if let point { drag?.pointer = point }
        let destination = point.flatMap { viewport.contains($0) ? move : nil }
        withAnimation(spring) {
            drag = nil
            if let (source, target) = destination, source != target {
                host.moveEditing(from: [source], to: target > source ? target + 1 : target)
            }
        } completion: {
            if drag == nil, liftedID == id { liftedID = nil }
        }
    }
}

private struct CardPointer: NSViewRepresentable {
    let click: () -> Void
    let start: (CGFloat, CGPoint) -> Void
    let move: (CGPoint) -> Void
    let end: (CGPoint) -> Void
    func makeNSView(context: Context) -> PointerView { PointerView() }
    func updateNSView(_ view: PointerView, context: Context) { view.input = self }

    // AppKit keeps delivering Escape while the pointer is down.
    final class PointerView: NSView {
        var input: CardPointer?
        private var press: CGPoint?
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            press = location(event)
        }
        override func mouseDragged(with event: NSEvent) {
            let point = location(event)
            if let press {
                guard hypot(point.x - press.x, point.y - press.y) >= 5 else { return }
                self.press = nil
                input?.start(press.y, point)
            } else { input?.move(point) }
        }
        override func mouseUp(with event: NSEvent) {
            let point = location(event)
            if let press {
                if hypot(point.x - press.x, point.y - press.y) < 5,
                   bounds.contains(convert(event.locationInWindow, from: nil)) { input?.click() }
            } else { input?.end(point) }
        }
        private func location(_ event: NSEvent) -> CGPoint {
            guard let content = window?.contentView else { return .zero }
            let point = content.convert(event.locationInWindow, from: nil)
            return CGPoint(x: point.x, y: content.isFlipped ? point.y : content.bounds.height - point.y)
        }
    }
}

private struct Actions<Items: View>: View {
    let name: String
    var compact = false
    @State private var hovered = false
    @ViewBuilder let items: () -> Items
    @State private var anchor = NSView()
    var body: some View {
        Button {
            let menu = NSHostingMenu(rootView: items())
            menu.popUp(positioning: nil, at: .init(x: 0, y: anchor.isFlipped ? anchor.bounds.height : 0), in: anchor)
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium))
                .foregroundStyle(compact && !hovered ? Color.secondary : .primary)
                .frame(width: compact ? 22 : 32, height: compact ? 24 : 32)
                .background(hovered && !compact ? Color.white.opacity(0.08) : .clear, in: .rect(cornerRadius: 6)).contentShape(.rect)
        }
        .onHover { hovered = $0 }
        .buttonStyle(.plain).modifier(FocusRing()).background(Anchor(view: anchor).allowsHitTesting(false).accessibilityHidden(true))
        .controlTitle("More actions for \(name)")
    }

    private struct Anchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}

struct AddEffectButton: View {
    let host: HostController, device: HostDeviceTarget?
    var setup = false
    @State private var pickerTarget: HostDeviceTarget?
    var body: some View {
        Button {
            host.rescan()
            pickerTarget = device
        } label: {
            if setup { Text("Add Effects…") }
            else { Label("Add Effect…", systemImage: "plus") }
        }
        .buttonStyle(.borderedProminent).fixedSize().disabled(device == nil).accessibilityLabel(setup ? "Add Effects…" : "Add Effect")
        .accessibilityIdentifier(setup ? "setup-add-effect" : "add-effect")
        .sheet(item: $pickerTarget) { EffectPicker(host: host, device: $0, allowsMultiple: setup) }
        .onChange(of: device?.id) { pickerTarget = nil }
    }
}

private struct EffectPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var host: HostController
    let device: HostDeviceTarget, allowsMultiple: Bool
    @State private var search = ""
    @State private var publisher = ""
    @State private var added = 0
    @FocusState private var focused: Bool
    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = host.components.filter {
            (publisher.isEmpty || publisher == $0.manufacturer) &&
                (query.isEmpty || "\($0.manufacturer) \($0.name)".localizedStandardContains(query))
        }
        let results = matches.filter { $0.manufacturer == "Airwave" } + matches.filter { $0.manufacturer != "Airwave" }
        let publishers = Set(host.components.map(\.manufacturer)).subtracting([""])
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        VStack(alignment: .leading, spacing: 14) {
            Text(allowsMultiple ? "Add Effects" : "Add Effect").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search Audio Units", text: $search).textFieldStyle(.plain)
                        .focused($focused).accessibilityIdentifier("effect-search")
                        .onSubmit { if results.count == 1 { choose(results[0]) } }
                }
                .padding(8).background(HostAppearance.raised, in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)) }
                Picker("Publisher", selection: $publisher) {
                    Text("All Publishers").tag("")
                    ForEach(publishers, id: \.self) { Text($0) }
                }
                .labelsHidden().frame(width: 136).accessibilityIdentifier("effect-publisher")
            }
            if host.components.isEmpty {
                emptyState("puzzlepiece", "No compatible Audio Units", "Install an Audio Unit effect, then rescan.")
            } else if results.isEmpty {
                emptyState("magnifyingglass", "No matches", "Try a different search or publisher.",
                      action: Button(publisher.isEmpty ? "Clear Search" : "Clear Filters") {
                          search = ""
                          publisher = ""
                          focused = true
                      })
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(results) { effect in
                            Button { choose(effect) } label: {
                                HStack {
                                    effectTitle(effect.name, effect.manufacturer)
                                    Spacer()
                                    Image(systemName: "plus").foregroundStyle(Color.accentColor)
                                }
                                .padding(8).contentShape(.rect)
                            }
                            .buttonStyle(.borderless).accessibilityLabel("Add \(effect.name)")
                            Divider()
                        }
                    }
                }
                .id(publisher)
            }
            HStack {
                Button("Rescan", action: host.rescan)
                Spacer()
                if added > 0 { Text("\(added) added").font(.callout).foregroundStyle(.secondary) }
                Button(allowsMultiple ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 450, height: 380).background(HostAppearance.canvas)
        .onAppear { focused = true }.onChange(of: publishers) { if !publishers.contains(publisher) { publisher = "" } }
    }

    private func choose(_ effect: EffectComponent) {
        if allowsMultiple { host.selectEditingDevice(device.id) }
        guard host.addEditing(effect) else { return }
        if allowsMultiple { added += 1 }
        else { dismiss() }
    }
}
