import AppKit
import SwiftUI

enum HostAppearance {
    static let canvas = Color(white: 17.0 / 255)
    static let raised = Color(white: 29.0 / 255)
}

extension View {
    func controlTitle(_ title: String) -> some View {
        help(title).accessibilityLabel(title)
    }

    func hostPanel() -> some View {
        background(HostAppearance.raised, in: .rect(cornerRadius: 8))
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

    var body: some View {
        VStack(spacing: 24) {
            header
            ZStack(alignment: .topLeading) {
                switch shell.page {
                case .setup:
                    HostSetupView(host: host, shell: shell, step: $shell.setupCheckpoint)
                case .effects:
                    EffectsPage(host: host)
                case .mixer:
                    HostPage(title: "Mixer", subtitle: "Set volume and output for individual apps.") {
                        ScrollView { Mixer(host: host, compact: false) }
                            .accessibilityIdentifier("app-mixer-list")
                    }
                case .settings:
                    settings
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(24)
        .frame(width: Self.contentSize.width, height: Self.contentSize.height)
        .background(HostAppearance.canvas.ignoresSafeArea())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: shell.page)
        .preferredColorScheme(.dark)
        .confirmationDialog("Quit Airwave?", isPresented: $confirmsQuit) {
            Button("Quit Airwave", role: .destructive, action: requestQuit)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Audio processing will stop.")
        }
    }

    private var header: some View {
        let setup = shell.page == .setup
        let state = host.isEnabled ? "On" : "Off"
        return ZStack {
            HStack {
                HostBrand()
                if !setup, let notice = host.processingNotice {
                    NoticeButton(notice: notice) {
                        shell.showSetup()
                        shell.setupCheckpoint = .capture
                    }
                    .accessibilityIdentifier("route-status")
                }
                Spacer()
                if !setup {
                    Button(state, systemImage: "power") { host.setEnabled(!host.isEnabled) }
                        .frame(width: 62)
                        .foregroundStyle(host.isEnabled ? Color.primary : .secondary)
                        .help(host.isEnabled ? "Bypass all effects and app volume adjustments" : "Resume audio processing")
                        .accessibilityLabel(host.isEnabled ? "Bypass Processing" : "Resume Processing")
                        .accessibilityValue(state)
                        .accessibilityIdentifier("global-bypass")
                }
                if shell.setupCompleted {
                    Button("Quit Airwave", systemImage: "rectangle.portrait.and.arrow.right") { confirmsQuit = true }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.red)
                        .help("Quit Airwave")
                        .accessibilityIdentifier("quit-host")
                }
            }
            if setup {
                HostSetupProgress(host: host, step: $shell.setupCheckpoint)
            } else {
                HStack {
                    tab(.mixer, "Mixer", "slider.vertical.3", "app-mixer")
                    tab(.effects, "Effects", "slider.horizontal.3", "effects")
                    tab(.settings, "Settings", "gearshape", "application-settings")
                }
            }
        }
        .buttonStyle(.borderless)
        .frame(height: 44)
    }

    private func tab(_ page: ShellPage, _ title: String, _ icon: String, _ id: String) -> some View {
        let selected = shell.page == page
        return Button {
            if page == .effects { shell.showEffects() }
            else { shell.page = page }
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .padding(10)
                .background(selected ? HostAppearance.raised : .clear, in: .rect(cornerRadius: 8))
                .contentShape(.rect)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private var settings: some View {
        HostPage(title: "Settings", subtitle: "Manage startup, menu bar access, and updates.") {
            Form {
                HostPreferenceRows(shell: shell)
                Section {
                    Button("Setup & Troubleshooting", systemImage: "wrench.and.screwdriver", action: shell.showSetup)
                        .accessibilityIdentifier("setup-troubleshooting")
                    LabeledContent {
                        if !updates.isAvailable {
                            Text("Unavailable in this build")
                        } else if updates.isChecking {
                            ProgressView().controlSize(.small).accessibilityLabel("Checking for updates")
                        } else {
                            Button(updates.actionTitle, action: updates.checkForUpdates)
                                .disabled(!updates.canCheck)
                                .accessibilityIdentifier("check-for-updates")
                        }
                    } label: {
                        Label("Software Update", systemImage: "arrow.trianglehead.clockwise.rotate.90")
                        if let status = updates.statusLabel { Text(status) }
                    }
                    LabeledContent("Version", value: updates.installedVersion)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
    }
}

struct HostPreferenceRows: View {
    @ObservedObject var shell: ShellModel

    var body: some View {
        VStack(alignment: .leading) {
            Toggle("Launch at Login", systemImage: "play.circle.fill",
                   isOn: Binding(get: { shell.launchesAtLogin }, set: shell.setLaunchAtLogin))
                .accessibilityIdentifier("launch-at-login")
            if let error = shell.loginItemError { Text(error).foregroundStyle(.orange) }
            Divider()
            Toggle("Show in Menu Bar", systemImage: "menubar.rectangle",
                   isOn: Binding(get: { shell.showsMenuBar }, set: shell.setMenuBarVisible))
                .accessibilityIdentifier("show-in-menu-bar")
        }
        .toggleStyle(.switch)
        .padding(12)
        .hostPanel()
    }
}

private struct HostBrand: View {
    var size: CGFloat = 24

    var body: some View {
        HStack {
            Image("AirwaveMark").renderingMode(.template).resizable()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
            Text("Airwave").font(.headline)
        }
    }
}

struct HostPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
            Text(subtitle).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NoticeButton: View {
    let notice: HostProcessingNotice
    var troubleshoot: (() -> Void)?
    @State private var showing = false

    var body: some View {
        Button("Audio Issue", systemImage: "exclamationmark.triangle") { showing.toggle() }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.orange)
            .help(notice.message)
            .popover(isPresented: $showing) {
                VStack(alignment: .leading) {
                    Text(notice.message).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("notice-details")
                    if case .captureFailure = notice, let troubleshoot {
                        Button("Troubleshoot…") {
                            showing = false
                            troubleshoot()
                        }
                        .accessibilityIdentifier("troubleshoot-capture")
                    }
                }
                .padding()
                .frame(width: 260)
            }
    }
}

private extension HostDeviceTarget {
    var resetTitle: String { isConnected ? "Reset Effects" : "Remove Saved Profile" }
}

private struct EffectsPage: View {
    @ObservedObject var host: HostController
    @State private var showingEffects = false
    @State private var configuring: HostDeviceTarget?
    @State private var pending: HostDeviceTarget?

    var body: some View {
        let devices = host.outputDevices
        let editing = devices.first { $0.id == host.editingDeviceUID }
        let live = devices.first(where: \.isCurrent)
        HostPage(title: "Effects", subtitle: "Build an effect chain for each audio output.") {
            if !devices.isEmpty {
                HStack {
                    deviceMenu(devices, editing, live)
                    if let editing {
                        deviceActions(editing)
                        if !editing.isCurrent, let live {
                            Button("Live Output", systemImage: "arrow.uturn.backward", action: host.selectCurrentOutputForEditing)
                                .buttonStyle(.borderless)
                                .help("Edit the chain for \(live.name)")
                                .accessibilityLabel("Edit Live Output")
                                .accessibilityHint(live.name)
                                .accessibilityIdentifier("live-output")
                        }
                        Spacer()
                        Button("Add Effect…", systemImage: "plus") {
                            host.rescan()
                            showingEffects = true
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Add Effect")
                        .accessibilityIdentifier("add-effect")
                    }
                }
            }
            if !host.editingSlots.isEmpty {
                EffectChain(host: host).id(host.editingDeviceUID)
            } else if editing != nil {
                ContentUnavailableView("No effects yet", systemImage: "slider.horizontal.3",
                                       description: Text("Add an Audio Unit to process audio for this output."))
            } else if devices.isEmpty {
                ContentUnavailableView("No audio output", systemImage: "speaker.slash",
                                       description: Text("Connect a supported output to add effects."))
            } else {
                ContentUnavailableView("Choose a device", systemImage: "speaker.wave.2",
                                       description: Text("Pick an output to edit its effect chain."))
            }
        }
        .sheet(isPresented: $showingEffects) { EffectPicker(host: host, add: host.addEditing) }
        .sheet(item: $configuring) { OutputConfiguration(host: host, target: $0) }
        .onChange(of: host.editingDeviceUID) { showingEffects = false }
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

    private func deviceMenu(_ devices: [HostDeviceTarget], _ editing: HostDeviceTarget?, _ live: HostDeviceTarget?) -> some View {
        let name = editing?.name ?? "Choose Device"
        let current = editing?.isCurrent == true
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
            HStack {
                if current { Image(systemName: "speaker.wave.2") }
                Text(name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
            }
        }
        .fixedSize()
        .help(current ? name : live.map { "Editing \(name). \($0.name) is the live output." } ?? name)
        .accessibilityLabel("Editing audio device")
        .accessibilityValue(current ? "\(name), live output" : editing?.name ?? "")
        .accessibilityIdentifier("current-output")
    }

    private func deviceActions(_ device: HostDeviceTarget) -> some View {
        Actions(name: device.name) {
            Button("Configure Output…") { configuring = device }
                .disabled(!(2...16).contains(device.outputChannelCount) && device.outputChannels == nil)
            Divider()
            Button("\(device.resetTitle)…", role: .destructive) { pending = device }
                .disabled(device.isConnected ? host.editingSlots.isEmpty : !device.hasProfile)
        }
        .accessibilityIdentifier("device-actions")
    }
}

private struct OutputConfiguration: View {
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

struct HostMenuPopover: View {
    @ObservedObject var host: HostController
    @ObservedObject var shell: ShellModel
    let openWindow: () -> Void
    let openSetup: () -> Void
    let quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HostBrand(size: 16)
            Divider()
            if shell.setupCompleted && !host.isEnabled {
                HStack {
                    Text("Processing off").foregroundStyle(.orange)
                    Spacer()
                    Button("Resume") { host.setEnabled(true) }
                        .accessibilityLabel("Resume Processing")
                        .accessibilityIdentifier("menu-resume-processing")
                }
            }
            if let notice = host.processingNotice {
                DisclosureGroup {
                    Text(notice.message).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("menu-warning-details")
                    if case .captureFailure = notice { Button("Troubleshoot…", action: openSetup) }
                } label: {
                    Label("Audio Issue", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                .accessibilityIdentifier("menu-audio-issue")
            }
            if shell.setupCompleted {
                Mixer(host: host, compact: true)
                Divider()
            } else {
                action("Complete Set Up…", openSetup)
            }
            action("Settings…", openWindow)
            Divider()
            action("Quit Airwave", quit)
        }
        .padding(14)
        .frame(width: shell.setupCompleted ? 352 : 292)
        .environment(\.colorScheme, .dark)
        .background(HostAppearance.canvas)
    }

    private func action(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .buttonStyle(.borderless)
    }
}

private struct Mixer: View {
    @ObservedObject var host: HostController
    let compact: Bool
    @State private var expanded = false

    var body: some View {
        let recent = host.recentMixerRows
        let saved = host.mixerRows.filter { $0.isAdjusted && !$0.isRecent }
        let devices = host.connectedOutputDevices
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            Text("Applications").font(.headline).accessibilityAddTraits(.isHeader)
            if recent.isEmpty {
                Text("Play audio to see apps here.").foregroundStyle(.secondary)
            } else if compact {
                ScrollView { rows(recent, content: app) }
                    .frame(height: CGFloat(min(6, recent.count)) * 40)
                    .accessibilityIdentifier("menu-app-mixer-list")
            } else {
                rows(recent, content: app)
            }
            if compact || !saved.isEmpty {
                Button {
                    expanded.toggle()
                } label: {
                    HStack {
                        Text(compact ? "Output Devices" : "Saved Adjustments")
                        Spacer()
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                    }
                    .font(.headline)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier(compact ? "menu-output-volume" : "saved-adjustments")
                if !compact, expanded { rows(saved, content: app) }
            }
            if !compact { Text("Output Devices").font(.headline).accessibilityAddTraits(.isHeader) }
            if !compact || expanded {
                if devices.isEmpty {
                    Text("No connected outputs.").foregroundStyle(.secondary)
                } else if compact {
                    ScrollView { rows(devices, content: output) }
                        .frame(height: CGFloat(min(5, devices.count)) * 40)
                } else {
                    rows(devices, content: output)
                }
            }
        }
        .font(.callout)
    }

    private func rows<Item: Identifiable, Row: View>(_ items: [Item], content: @escaping (Item) -> Row) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(items) { item in
                content(item).frame(height: compact ? 40 : 52)
                if !compact, item.id != items.last?.id { Divider() }
            }
        }
        .padding(.horizontal, compact ? 0 : 12)
        .background(compact ? .clear : HostAppearance.raised, in: .rect(cornerRadius: 8))
    }

    private func output(_ device: HostDeviceTarget) -> some View {
        HStack {
            Text(device.name).lineLimit(1).help(device.name)
                .frame(width: compact ? 134 : 184, alignment: .leading)
            if let volume = host.outputVolumes[device.id] {
                let level = Binding(get: { host.outputVolumes[device.id] ?? volume },
                                    set: { host.setOutputVolume($0, for: device.id) })
                HostVolumeSlider(value: level, maximum: 1, label: "\(device.name) volume",
                                 identifier: "output-volume.\(device.id)")
                Image(systemName: "keyboard")
                    .frame(width: 30)
                    .help("Your Mac’s volume keys control this output.")
                    .accessibilityLabel("Controlled by volume keys")
                    .opacity(device.isCurrent ? 1 : 0)
            } else {
                Spacer()
                Text("Volume unavailable").font(.caption)
            }
        }
    }

    private func app(_ row: AppMixerRow) -> some View {
        HStack {
            (row.icon.map { Image(nsImage: $0) } ?? Image(systemName: "app"))
                .resizable().scaledToFit().frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).lineLimit(1).help(row.name)
                    .accessibilityIdentifier("app-mixer-name.\(row.id)")
                if !compact { outputMenu(row) }
            }
            .frame(width: compact ? 106 : 156, alignment: .leading)
            let level = Binding(get: { host.mixerRows.first(where: { $0.id == row.id })?.volume ?? row.volume },
                                set: { host.setAppVolume($0, for: row.id) })
            HostVolumeSlider(value: level, maximum: 100, label: "\(row.name) volume",
                             identifier: "app-mixer-volume.\(row.id)", isMuted: row.isMuted)
            Button { host.setAppMuted(!row.isMuted, for: row.id) } label: {
                Image(systemName: row.isMuted ? "speaker.slash" : "speaker.wave.2")
                    .foregroundStyle(row.isMuted ? Color.accentColor : .primary)
                    .frame(width: 30, height: 28).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .controlTitle(row.isMuted ? "Unmute \(row.name)" : "Mute \(row.name)")
            .accessibilityIdentifier("app-mixer-mute.\(row.id)")
        }
        .contentShape(.rect)
        .contextMenu {
            if !compact, row.isAdjusted, !row.isRecent {
                Button("Clear Saved Adjustment") { host.resetAppAdjustment(for: row.id) }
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
        return Menu(title) {
            Picker("Output", selection: selection) {
                Text("Follow System Output").tag(nil as String?)
                if let pin = row.output, pinned == nil {
                    Text("\(pin.name) (Unavailable)").tag(Optional(pin.uid)).disabled(true)
                }
                ForEach(devices) { Text($0.name).tag(Optional($0.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .font(.caption)
        .lineLimit(1)
        .help(fallback.map { "Pinned to \(selected). Using \($0)." } ?? title)
        .accessibilityLabel("\(row.name) output")
        .accessibilityValue(title)
        .accessibilityIdentifier("app-mixer-output.\(row.id)")
    }
}

struct HostEditorHeader: View {
    static let height: CGFloat = 44
    @ObservedObject var host: HostController
    let slot: EffectSlot
    let deviceUID: String

    var body: some View {
        let current = host.effectSlot(slot.id, for: deviceUID)
        HStack {
            Text(slot.name).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("editor-effect-title")
            Spacer()
            BypassButton(slot: current ?? slot) { host.setBypass(slot.id, $0, for: deviceUID) }
                .disabled(current == nil || current?.migrationIssue != nil)
                .accessibilityIdentifier("editor-bypass-effect")
        }
        .padding(.horizontal, 14)
        .frame(height: Self.height)
        .background(HostAppearance.canvas)
    }
}

private struct BypassButton: View {
    let slot: EffectSlot
    let set: (Bool) -> Void

    var body: some View {
        Button { set(!slot.isBypassed) } label: {
            Image(systemName: "power")
                .foregroundStyle(slot.isBypassed ? Color.secondary : .primary)
                .frame(width: 32, height: 32).contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .controlTitle(slot.isBypassed ? "Enable \(slot.name)" : "Bypass \(slot.name)")
        .accessibilityValue(slot.isBypassed ? "Off" : "On")
    }
}

struct EffectChain: View {
    @ObservedObject var host: HostController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragging: UUID?
    @State private var startY: CGFloat = 0
    @State private var pointer = CGPoint.zero
    @State private var viewport = CGRect.zero
    @State private var scrollY: CGFloat = 0
    @State private var position = ScrollPosition()
    @State private var monitor: Any?

    private let height: CGFloat = 52
    private var slots: [EffectSlot] { host.editingSlots }
    private var offset: CGFloat { pointer.y + scrollY - startY }
    private var spring: Animation? { reduceMotion ? nil : .interactiveSpring(duration: 0.24) }
    private var limit: CGFloat { max(0, CGFloat(slots.count) * height - viewport.height) }

    private var move: (source: Int, target: Int)? {
        guard let dragging, let source = slots.firstIndex(where: { $0.id == dragging }) else { return nil }
        return (source, min(slots.count - 1, max(0, source + Int((offset / height).rounded()))))
    }

    private var scrollStep: CGFloat {
        guard dragging != nil, viewport.contains(pointer) else { return 0 }
        if pointer.y < viewport.minY + 28, scrollY > 0 { return -6 }
        if pointer.y > viewport.maxY - 28, scrollY < limit { return 6 }
        return 0
    }

    var body: some View {
        let issues = host.editingSlotIssues
        let preview = move
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    let lifted = dragging == slot.id && !reduceMotion
                    card(slot, index, issues[slot.id])
                        .frame(height: height)
                        .background(lifted ? Color(white: 0.2) : .clear, in: .rect(cornerRadius: 8))
                        .overlay(alignment: .bottom) {
                            if !lifted, index + 1 < slots.count { Divider().padding(.leading, 46) }
                        }
                        .offset(y: displacement(index, preview))
                        .zIndex(lifted ? 1 : 0)
                        .animation(lifted ? nil : spring, value: preview?.target)
                }
            }
            .hostPanel()
            .overlay(alignment: .top) {
                if reduceMotion, let (source, target) = preview, source != target {
                    Capsule().fill(Color.accentColor).frame(height: 2)
                        .offset(y: CGFloat(target > source ? target + 1 : target) * height - 1)
                        .allowsHitTesting(false)
                }
            }
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.visibleRect.minY }) { _, y in scrollY = y }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { viewport = $0 }
        .task(id: scrollStep) {
            while !Task.isCancelled, scrollStep != 0 {
                position.scrollTo(y: min(limit, max(0, scrollY + scrollStep)))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in cancel() }
        .onDisappear(perform: cancel)
        .accessibilityIdentifier("effect-chain")
    }

    private func displacement(_ index: Int, _ preview: (Int, Int)?) -> CGFloat {
        guard !reduceMotion, let (source, target) = preview else { return 0 }
        if index == source { return offset }
        if source < index, index <= target { return -height }
        if target <= index, index < source { return height }
        return 0
    }

    private func card(_ slot: EffectSlot, _ index: Int, _ issue: String?) -> some View {
        ZStack(alignment: .trailing) {
            Button { host.openEditingEditor(slot.id) } label: {
                HStack {
                    Image(systemName: "line.3.horizontal").frame(width: 25)
                    VStack(alignment: .leading) {
                        Text(slot.name).fontWeight(.semibold)
                        if !slot.manufacturer.isEmpty { Text(slot.manufacturer).font(.caption).foregroundStyle(.secondary) }
                    }
                    if slot.isBypassed { Image(systemName: "slash.circle") }
                }
                .foregroundStyle(slot.isBypassed ? Color.secondary : .primary)
                .lineLimit(1)
                .padding(.leading, 12)
                .padding(.trailing, issue == nil ? 84 : 116)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .controlTitle("Open \(slot.name) controls")
            .accessibilityValue(slot.isBypassed ? "Bypassed" : "Enabled")
            .accessibilityIdentifier("open-editor")
            .overlay {
                CardPointer(click: { host.openEditingEditor(slot.id) },
                            start: { start(slot.id, $0) }, move: { pointer = $0 }, end: finish)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 2) {
                if let issue {
                    NoticeButton(notice: .warning(issue))
                        .accessibilityLabel("Issue with \(slot.name)")
                        .accessibilityIdentifier("effect-issue")
                }
                if slot.migrationIssue == nil {
                    BypassButton(slot: slot) { host.setEditingBypass(slot.id, $0) }
                        .accessibilityIdentifier("bypass-effect")
                }
                Actions(name: slot.name) {
                    Button("Move Up") { host.moveEditing(from: [index], to: index - 1) }.disabled(index == 0)
                    Button("Move Down") { host.moveEditing(from: [index], to: index + 2) }.disabled(index + 1 == slots.count)
                    Divider()
                    Button("Remove Effect", role: .destructive) { host.removeEditing(slot.id) }
                }
                .accessibilityIdentifier("effect-actions")
            }
            .padding(.trailing, 8)
        }
    }

    private func start(_ id: UUID, _ y: CGFloat) {
        guard slots.count > 1 else { return }
        dragging = id
        startY = y + scrollY
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            cancel()
            return nil
        }
    }

    private func cancel() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        dragging = nil
    }

    private func finish(_ point: CGPoint) {
        pointer = point
        withAnimation(spring) {
            defer { cancel() }
            guard viewport.contains(point), let (source, target) = move, source != target else { return }
            host.moveEditing(from: [source], to: target > source ? target + 1 : target)
        }
    }
}

private struct CardPointer: NSViewRepresentable {
    let click: () -> Void
    let start: (CGFloat) -> Void
    let move: (CGPoint) -> Void
    let end: (CGPoint) -> Void

    func makeNSView(context: Context) -> PointerView { PointerView() }
    func updateNSView(_ view: PointerView, context: Context) { view.input = self }

    // AppKit keeps delivering Escape while the pointer is down.
    final class PointerView: NSView {
        var input: CardPointer?
        private var press = CGPoint.zero
        private var dragging = false
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            press = location(event)
            dragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            let point = location(event)
            if !dragging, hypot(point.x - press.x, point.y - press.y) >= 5 {
                dragging = true
                input?.start(press.y)
            }
            if dragging { input?.move(point) }
        }

        override func mouseUp(with event: NSEvent) {
            let point = location(event)
            if dragging { input?.end(point) }
            else if hypot(point.x - press.x, point.y - press.y) < 5,
                    bounds.contains(convert(event.locationInWindow, from: nil)) { input?.click() }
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
    @ViewBuilder let items: () -> Items

    @State private var anchor = NSView()

    var body: some View {
        Button {
            let menu = NSHostingMenu(rootView: items())
            menu.popUp(positioning: nil, at: .init(x: 0, y: anchor.isFlipped ? anchor.bounds.height : 0), in: anchor)
        } label: {
            Image(systemName: "ellipsis").frame(width: 32, height: 32).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(Anchor(view: anchor).allowsHitTesting(false).accessibilityHidden(true))
        .controlTitle("More actions for \(name)")
    }

    private struct Anchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}

struct EffectPicker: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var host: HostController
    var allowsMultiple = false
    @State private var search = ""
    @State private var publisher = ""
    @State private var added = 0
    @FocusState private var focused: Bool
    let add: (EffectComponent) -> Bool

    private var matches: [EffectComponent] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = host.components.filter {
            (publisher.isEmpty || publisher == $0.manufacturer) &&
                (query.isEmpty || "\($0.manufacturer) \($0.name)".localizedStandardContains(query))
        }
        return results.filter { $0.manufacturer == "Airwave" } + results.filter { $0.manufacturer != "Airwave" }
    }

    var body: some View {
        let results = matches
        let publishers = Set(host.components.map(\.manufacturer)).subtracting([""])
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        VStack(alignment: .leading, spacing: 14) {
            Text(allowsMultiple ? "Add Effects" : "Add Effect").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            HStack {
                TextField("Search Audio Units", text: $search)
                    .focused($focused)
                    .accessibilityIdentifier("effect-search")
                    .onSubmit { if results.count == 1 { choose(results[0]) } }
                Picker("Publisher", selection: $publisher) {
                    Text("All Publishers").tag("")
                    ForEach(publishers, id: \.self) { Text($0) }
                }
                .labelsHidden()
                .frame(width: 136)
                .accessibilityIdentifier("effect-publisher")
            }
            if host.components.isEmpty {
                ContentUnavailableView("No compatible Audio Units", systemImage: "puzzlepiece",
                                       description: Text("Install an Audio Unit effect, then rescan."))
            } else if results.isEmpty {
                ContentUnavailableView {
                    Label("No matches", systemImage: "magnifyingglass")
                } description: {
                    Text("Try a different search or publisher.")
                } actions: {
                    Button(publisher.isEmpty ? "Clear Search" : "Clear Filters") {
                        search = ""
                        publisher = ""
                        focused = true
                    }
                }
            } else {
                List(results) { effect in
                    Button { choose(effect) } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(effect.name).fontWeight(.medium)
                                if !effect.manufacturer.isEmpty { Text(effect.manufacturer).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            Image(systemName: "plus").foregroundStyle(Color.accentColor)
                        }
                        .padding(6)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Add \(effect.name)")
                }
                .id(publisher)
            }
            HStack {
                Button("Rescan", action: host.rescan)
                Spacer()
                if added > 0 { Text("\(added) added").foregroundStyle(.secondary) }
                Button(allowsMultiple ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 450, height: 380)
        .background(HostAppearance.canvas)
        .onAppear { focused = true }
        .onChange(of: publishers) { if !publishers.contains(publisher) { publisher = "" } }
    }

    private func choose(_ effect: EffectComponent) {
        guard add(effect) else { return }
        if allowsMultiple { added += 1 }
        else { dismiss() }
    }
}
