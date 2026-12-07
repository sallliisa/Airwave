import AppKit
import AudioToolbox
import AVFoundation
import Combine
import CoreAudio
import CoreAudioKit
import SwiftUI
import Synchronization

struct HostDeviceTarget: Identifiable, Equatable {
    let id: String
    let name: String
    let isCurrent: Bool
    let isConnected: Bool
    let canRouteApps: Bool
    let hasProfile: Bool
    let outputChannels: StereoOutputChannels?
    let outputChannelCount: Int
    let preferredOutputChannels: StereoOutputChannels?
}

enum CaptureCheckStatus: Equatable {
    case idle
    case checking
    case verified
    case failed(String)
}

enum HostProcessingNotice {
    case information(String)
    case warning(String)
    case captureFailure(String)

    var message: String {
        switch self {
        case .information(let message), .warning(let message), .captureFailure(let message): message
        }
    }

    var isWarning: Bool {
        if case .information = self { return false }
        return true
    }
}

@MainActor
final class HostController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var outputName = "No audio output"
    @Published private(set) var components: [EffectComponent] = []
    @Published private(set) var isEnabled = true
    @Published private(set) var status = "Normal macOS playback"
    @Published private(set) var editingDeviceUID: String?
    @Published private(set) var captureCheck: CaptureCheckStatus = .idle
    @Published private(set) var mixerRows: [AppMixerRow] = []
    @Published private(set) var outputVolumes: [String: Double] = [:]
    @Published private var profiles: [String: DeviceProfile] = [:]
    @Published private var connected: [OutputDevice] = []
    @Published private var currentDeviceUID: String?
    @Published private var effectIssues: [String: [UUID: String]] = [:]

    private enum Playback {
        case native
        case startingCheck(explicit: Bool)
        case checking(SystemAudioRoute, CaptureSignal, explicit: Bool, started: Date)
        case processing
        case failed(String)

        var route: SystemAudioRoute? {
            switch self {
            case .checking(let route, _, _, _): route
            case .native, .startingCheck, .processing, .failed: nil
            }
        }
    }

    // A route is handed to the main actor only after the worker stops touching it.
    private enum VerificationStart: @unchecked Sendable {
        case started(SystemAudioRoute)
        case failed(String, cleanup: SystemAudioRoute?)

        var route: SystemAudioRoute? {
            switch self {
            case .started(let route): route
            case .failed(_, let cleanup): cleanup
            }
        }
    }

    private let store: ProfileStore
    private let defaults: UserDefaults
    private let presetLibrary: PresetMigrationStore?
    private let migrationWarning: String?
    @Published private var presetUpgradeWarning: String?
    private var presetUpgrade: Task<Void, Never>?
    private let currentOutput: () throws -> OutputDevice
    private let availableOutputs: () -> [OutputDevice]
    private let systemChain: RenderChain
    private let effectCatalog: EffectCatalog
    private let makeVerificationRoute: VerificationRouteFactory
    private let makePlaybackRoute: PlaybackRouteFactory
    private let mixer: AppMixer
    private let appPlaybackMute = SystemAudioRoute.AppPlaybackMute()
    private let audioApplications = AudioApplicationCatalog()
    private struct LiveRoute {
        let route: SystemAudioRoute
        var configuration: PlaybackRouteConfiguration
        var lastCallbacks: UInt64
        var lastCallbackTime = Date()
    }

    private struct RouteRejection {
        let output: OutputDevice
        let failures: Int
        let retryAfter: Date?

        var shouldRetry: Bool { retryAfter.map { $0 <= Date() } ?? false }
    }

    private var routes: [String: LiveRoute] = [:]
    @Published private var rejectedOutputs: [String: RouteRejection] = [:]
    private var rejectedSystemRoute: PlaybackRouteConfiguration?
    private var lastDeviceScan = Date.distantPast
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var observedOutputProperties: [AudioObjectPropertySelector] = []
    private var suspendedForSleep = false
    private var storageError: String?
    private var storageReadOnly = false
    private var output: OutputDevice?
    private var effectsByOutput: [String: OutputEffects] = [:]
    private var playback: Playback = .native
    private var verificationStartup: Task<VerificationStart, Never>?
    private var pendingCleanup: [SystemAudioRoute] = []
    private var captureVerified = false
    private var recoveryAttempted = false
    private var heartbeat: Timer?
    private struct Editor {
        let deviceUID: String
        let effect: LiveEffect
        let spatialLayout: InputLayout?
        let window: NSWindow
    }

    private var editors: [UUID: Editor] = [:]
    private var openingEditors: [UUID: UUID] = [:]
    private var probeSound: NSSound?

    typealias PlaybackRouteFactory = (PlaybackRouteConfiguration, RenderChain) throws -> SystemAudioRoute
    typealias VerificationRouteFactory = @Sendable (OutputDevice, StereoOutputChannels?, @escaping StereoRender) throws -> SystemAudioRoute

    init(
        store: ProfileStore = ProfileStore(), defaults: UserDefaults = .standard,
        presetLibrary: PresetMigrationStore? = nil,
        migrationWarning: String? = nil,
        currentOutput: @escaping () throws -> OutputDevice = SystemAudioRoute.currentOutput,
        availableOutputs: @escaping () -> [OutputDevice] = SystemAudioRoute.availableOutputs,
        chain: RenderChain = RenderChain(),
        effectCatalog: EffectCatalog = EffectCatalog(),
        makeVerificationRoute: @escaping VerificationRouteFactory = { output, channels, render in
            try SystemAudioRoute(output: output, verification: true, outputChannels: channels, render: render)
        },
        makePlaybackRoute: @escaping PlaybackRouteFactory = { configuration, chain in
            try configuration.makeRoute(capturedRender: chain.renderCaptured, render: chain.render)
        }
    ) {
        self.store = store
        self.defaults = defaults
        self.presetLibrary = presetLibrary
        self.migrationWarning = migrationWarning
        self.currentOutput = currentOutput
        self.availableOutputs = availableOutputs
        self.systemChain = chain
        self.effectCatalog = effectCatalog
        self.makeVerificationRoute = makeVerificationRoute
        self.makePlaybackRoute = makePlaybackRoute
        mixer = AppMixer(defaults: defaults)
        super.init()
        isEnabled = defaults.object(forKey: "ProcessingEnabled") == nil || defaults.bool(forKey: "ProcessingEnabled")
        do {
            let saved = try store.load()
            profiles = saved.mapValues { profile in
                var profile = profile
                profile.slots = profile.slots.map { $0.updatingManufacturer().adoptingSpatialBypass() }
                return profile
            }
            if profiles != saved { persistProfiles() }
        } catch {
            storageReadOnly = true
            storageError = "Saved chains could not be read. Their file is preserved."
        }
        rescan()
        refreshOutput()
        refreshDevices()
        scanAudioApplications()
        startWatchingOutputs()
        audioApplications.startWatching { [weak self] in
            guard let self, !self.suspendedForSleep else { return }
            self.scanAudioApplications()
        }
        heartbeat = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if let heartbeat { RunLoop.main.add(heartbeat, forMode: .common) }
    }

    func rescan() {
        components = effectCatalog.list()
        startPresetUpgrade()
        effectIssues.removeAll()
        for runtime in effectsByOutput.values {
            for (id, slot) in runtime.slots {
                if case .failed = slot.effect { runtime.remove(id) }
            }
        }
        rejectedOutputs.removeAll()
        rejectedSystemRoute = nil
        if case .failed = playback {
            setPlayback(.native)
            captureVerified = false
            recoveryAttempted = false
        }
        updatePlayback()
    }

    private func startPresetUpgrade() {
        guard let presetLibrary, presetUpgrade == nil else { return }
        presetUpgrade = Task { [weak self, defaults, instantiate = effectCatalog.instantiate] in
            do {
                try await AudioUnitPresetUpgrade.migrate(from: presetLibrary, defaults: defaults, instantiate: instantiate)
                self?.presetUpgradeWarning = nil
            } catch where !Task.isCancelled {
                self?.presetUpgradeWarning = "Saved presets could not be imported. \(error.localizedDescription) Rescan Audio Units to retry."
            } catch {}
            self?.presetUpgrade = nil
        }
    }

    var outputDevices: [HostDeviceTarget] {
        let connectedIDs = Set(connected.map(\.uid))
        let offline = profiles.keys.filter { !connectedIDs.contains($0) }
        return (connectedOutputDevices + offline.map { deviceTarget($0, device: nil) }).sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    var connectedOutputDevices: [HostDeviceTarget] {
        connected.map { deviceTarget($0.uid, device: $0) }
    }

    private func deviceTarget(_ uid: String, device: OutputDevice?) -> HostDeviceTarget {
        let profile = profiles[uid]
        return HostDeviceTarget(
            id: uid,
            name: device?.name ?? profile?.name ?? uid,
            isCurrent: uid == currentDeviceUID,
            isConnected: device != nil,
            canRouteApps: canRouteApps(to: device),
            hasProfile: profile != nil,
            outputChannels: profile?.outputChannels,
            outputChannelCount: device?.routing?.outputChannelCount ?? 0,
            preferredOutputChannels: device?.routing?.preferredStereoChannels
        )
    }

    private func connectedDevice(_ uid: String) -> OutputDevice? {
        connected.first { $0.uid == uid }
    }

    var slotIssues: [UUID: String] { currentDeviceUID.flatMap { effectIssues[$0] } ?? [:] }

    var slots: [EffectSlot] { currentDeviceUID.flatMap { profiles[$0]?.slots } ?? [] }

    var editingSlots: [EffectSlot] { editingDeviceUID.flatMap { profiles[$0]?.slots } ?? [] }

    func effectSlot(_ id: UUID, for deviceUID: String) -> EffectSlot? {
        profiles[deviceUID]?.slots.first { $0.id == id }
    }

    var editingSlotIssues: [UUID: String] {
        var issues = editingDeviceUID.flatMap { effectIssues[$0] } ?? [:]
        for slot in editingSlots {
            if let issue = slot.migrationIssue {
                issues[slot.id] = issues[slot.id].map { "\(issue) \($0)" } ?? issue
            } else if issues[slot.id] == nil, !components.contains(where: { $0.id == slot.component }) {
                issues[slot.id] = "Audio Unit unavailable. Install it and rescan."
            }
        }
        return issues
    }

    func selectEditingDevice(_ uid: String) {
        guard outputDevices.contains(where: { $0.id == uid }) else { return }
        editingDeviceUID = uid
    }

    func configureOutput(for uid: String, channels: StereoOutputChannels?) throws {
        let saved = profiles[uid]?.outputChannels
        guard saved != channels else { return }
        if let channels {
            guard let output = connectedDevice(uid)?.routing else {
                throw SystemAudioRouteError.unsupportedOutput("Connect this output to configure its channels.")
            }
            if case .unsupported(let reason) = OutputRoutingResolver.resolve(output: output, channels: channels) {
                throw SystemAudioRouteError.unsupportedOutput(reason)
            }
        }
        let device = connectedDevice(uid)
        var profile = profiles[uid] ?? DeviceProfile(name: device?.name ?? uid,
                                                     sampleRate: device?.sampleRate, slots: [])
        profile.outputChannels = channels
        var updated = profiles
        updated[uid] = profile
        guard !storageReadOnly else {
            throw SystemAudioRouteError.unsupportedOutput(storageError ?? "Saved chains cannot be written.")
        }
        try store.save(updated)
        profiles = updated
        storageError = nil
        rejectedOutputs[uid] = nil
        rejectedSystemRoute = nil
        recoveryAttempted = false
        if uid == currentDeviceUID, case .failed = playback { setPlayback(.native) }
        updatePlayback()
    }

    func selectCurrentOutputForEditing() {
        if let currentDeviceUID { selectEditingDevice(currentDeviceUID) }
    }

    func addEditing(_ component: EffectComponent) {
        guard let uid = editingDeviceUID else { return }
        editProfile(uid) { $0.append(EffectSlot(component)) }
    }

    func removeEditing(_ id: UUID) {
        guard let uid = editingDeviceUID, effectSlot(id, for: uid) != nil else { return }
        editors[id]?.window.close()
        setEffectIssue(nil, slot: id, deviceUID: uid)
        editProfile(uid) { $0.removeAll { $0.id == id } }
    }

    func moveEditing(from indices: IndexSet, to destination: Int) {
        guard let uid = editingDeviceUID, destination >= 0, destination <= editingSlots.count,
              indices.allSatisfy({ editingSlots.indices.contains($0) }) else { return }
        editProfile(uid) { $0.move(fromOffsets: indices, toOffset: destination) }
    }

    func setEditingBypass(_ id: UUID, _ bypassed: Bool) {
        guard let uid = editingDeviceUID else { return }
        setBypass(id, bypassed, for: uid)
    }

    func setBypass(_ id: UUID, _ bypassed: Bool, for deviceUID: String) {
        guard let deviceSlots = profiles[deviceUID]?.slots,
              let index = deviceSlots.firstIndex(where: { $0.id == id }),
              deviceSlots[index].migrationIssue == nil else { return }
        if !bypassed, let runtime = effectsByOutput[deviceUID], let slot = runtime.slots[id] {
            switch slot.effect {
            case .failed:
                runtime.remove(id)
            case .loaded(let effect) where effect.stage.failure.load(ordering: .relaxed) != noErr:
                editors[id]?.window.close()
                runtime.remove(id)
            default: break
            }
        }
        editProfile(deviceUID) { $0[index].isBypassed = bypassed }
    }

    func resetEffects(for uid: String) {
        guard uid == currentDeviceUID || connectedDevice(uid) != nil,
              let profile = profiles[uid], !profile.slots.isEmpty else { return }
        closeEditors(for: [uid])
        effectIssues[uid] = nil
        editProfile(uid) { $0.removeAll() }
    }

    func removeSavedProfile(for uid: String) {
        guard uid != currentDeviceUID, connectedDevice(uid) == nil, profiles[uid] != nil else { return }
        closeEditors(for: [uid])
        effectIssues[uid] = nil
        profiles[uid] = nil
        repairEditingDevice()
        persistProfiles()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: "ProcessingEnabled")
        if !enabled, case .failed = captureCheck { captureCheck = .idle }
        rejectedOutputs.removeAll()
        recoveryAttempted = false
        setPlayback(.native)
        updatePlayback()
    }

    func setAppVolume(_ volume: Double, for id: String) {
        mixer.setVolume(volume, for: id)
        refreshMixerRows()
    }

    func setAppMuted(_ isMuted: Bool, for id: String) {
        mixer.setMuted(isMuted, for: id)
        refreshMixerRows()
    }

    func resetAppAdjustment(for id: String) {
        mixer.reset(id)
        refreshMixerRows()
    }

    func setAppOutput(_ uid: String?, for id: String) {
        let pin: AppMixerOutput?
        if let uid {
            guard let device = outputDevices.first(where: { $0.id == uid && $0.canRouteApps }) else { return }
            rejectedOutputs[uid] = nil
            pin = AppMixerOutput(uid: device.id, name: device.name)
        } else {
            pin = nil
        }
        mixer.setOutput(pin, for: id)
        refreshMixerRows()
    }

    func setOutputVolume(_ level: Double, for uid: String) {
        defer { refreshOutputVolumes() }
        guard let device = connectedDevice(uid), let volume = OutputDeviceVolume.read(from: device) else { return }
        try? volume.setLevel(level)
    }

    func appOutputFallback(for row: AppMixerRow) -> String? {
        guard isEnabled, let pin = row.output,
              !canRouteApps(to: connectedDevice(pin.uid)) || rejectedOutputs[pin.uid] != nil else { return nil }
        return output?.name
    }

    private func canRouteApps(to device: OutputDevice?) -> Bool {
        guard let device else { return false }
        return device.routing?.isVirtual != true && device.routing?.isAggregate != true
    }

    var processingNotice: HostProcessingNotice? {
        if !pendingCleanup.isEmpty { return .information(status) }
        if case .failed(let reason) = captureCheck { return .captureFailure(reason) }
        if let storageError { return .warning(storageError) }
        if let migrationWarning { return .warning(migrationWarning) }
        if let presetUpgradeWarning { return .warning(presetUpgradeWarning) }
        if rejectedSystemRoute != nil { return .warning(status) }
        switch playback {
        case .startingCheck, .checking: return .information(status)
        default: return nil
        }
    }

    func add(_ component: EffectComponent) {
        guard let currentDeviceUID else { return }
        editProfile(currentDeviceUID) { $0.append(EffectSlot(component)) }
    }

    func remove(_ id: UUID) {
        guard let uid = currentDeviceUID, effectSlot(id, for: uid) != nil else { return }
        editors[id]?.window.close()
        setEffectIssue(nil, slot: id, deviceUID: uid)
        editProfile(uid) { $0.removeAll { $0.id == id } }
    }

    func move(from indices: IndexSet, to destination: Int) {
        guard let currentDeviceUID, destination >= 0, destination <= slots.count,
              indices.allSatisfy({ slots.indices.contains($0) }) else { return }
        editProfile(currentDeviceUID) { $0.move(fromOffsets: indices, toOffset: destination) }
    }

    func setBypass(_ id: UUID, _ bypassed: Bool) {
        guard let currentDeviceUID else { return }
        setBypass(id, bypassed, for: currentDeviceUID)
    }

    func openEditingEditor(_ id: UUID) {
        guard let uid = editingDeviceUID, let slot = editingSlots.first(where: { $0.id == id }) else { return }
        if let editor = editors[id] {
            editor.window.makeKeyAndOrderFront(nil)
            return
        }
        guard openingEditors[id] == nil else { return }
        let runtime = effectsByOutput[uid]
        let choosingReplacement = slot.migrationIssue != nil
        if let runtime, runtime.slots[id]?.effect.unit == nil, !choosingReplacement { return }

        let token = UUID()
        openingEditors[id] = token
        let device = connectedDevice(uid)
        let rate = device?.sampleRate ?? profiles[uid]?.sampleRate ?? 48_000
        let name = device?.name ?? profiles[uid]?.name ?? uid
        Task { [weak self] in
            guard let self else { return }
            defer { if self.openingEditors[id] == token { self.openingEditors[id] = nil } }
            if PresetMigrationStore.supports(slot.component) { await self.presetUpgrade?.value }
            guard self.openingEditors[id] == token else { return }
            do {
                let effect: LiveEffect
                let layout: InputLayout?
                if let live = runtime?.slots[id]?.effect.unit {
                    effect = live
                    layout = runtime?.slots[id]?.layout
                } else {
                    var preview = slot
                    if choosingReplacement {
                        preview.isBypassed = false
                        preview.state = try PropertyListSerialization.data(
                            fromPropertyList: PresetDocument.emptyState(for: slot.component), format: .binary, options: 0
                        )
                    }
                    layout = runtime?.surroundLayout
                    effect = try await LiveEffect.load(
                        preview, sampleRate: rate, maximumFrames: SystemAudioRoute.maximumFrames, spatialLayout: layout,
                        equalizerOutput: (uid: uid, name: name, channelCount: device?.capturedChannelCount),
                        instantiate: self.effectCatalog.instantiate
                    )
                    if choosingReplacement {
                        guard let state = effect.unit.fullStateForDocument,
                              !PresetDocument.hasSelection(state, for: slot.component) else { throw EffectError.invalidState }
                    }
                }
                let custom = await effect.unit.requestViewController()
                guard self.openingEditors[id] == token,
                      self.profiles[uid]?.slots.contains(where: { $0.id == id }) == true,
                      self.effectsByOutput[uid] === runtime else { return }
                if let runtime, !choosingReplacement, runtime.slots[id]?.effect.unit !== effect { return }
                let controller = custom ?? NSHostingController(rootView: ParameterEditor(unit: effect.unit))
                let window = self.makeEditorWindow(controller, slot: slot, deviceUID: uid)
                window.delegate = self
                window.center()
                self.editors[id] = Editor(deviceUID: uid, effect: effect, spatialLayout: layout, window: window)
                self.setEffectIssue(nil, slot: id, deviceUID: uid)
                window.makeKeyAndOrderFront(nil)
            } catch {
                if self.openingEditors[id] == token,
                   self.profiles[uid]?.slots.contains(where: { $0.id == id }) == true {
                    self.setEffectIssue(error.localizedDescription, slot: id, deviceUID: uid)
                }
            }
        }
    }

    private func makeEditorWindow(_ editor: NSViewController, slot: EffectSlot, deviceUID: String) -> NSWindow {
        let content = editor.view
        let editorSize = [editor.preferredContentSize, content.frame.size].first {
            $0.width >= 240 && $0.height >= 120
        } ?? NSSize(width: 420, height: 300)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: editorSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = slot.name
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(HostAppearance.canvas)
        window.isReleasedWhenClosed = false

        let container = NSViewController()
        container.view = NSView()
        container.addChild(editor)
        window.contentViewController = container

        let header = NSHostingView(rootView: HostEditorHeader(host: self, slot: slot, deviceUID: deviceUID))
        header.appearance = NSAppearance(named: .darkAqua)
        header.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        let root = container.view
        root.addSubview(header)
        root.addSubview(content)

        let nativeTitlebarHeight = root.bounds.height - window.contentLayoutRect.height
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: HostEditorHeader.height),
            content.topAnchor.constraint(equalTo: header.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        window.setContentSize(NSSize(width: editorSize.width, height: editorSize.height + HostEditorHeader.height + nativeTitlebarHeight))
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = editors.first(where: { $0.value.window === window })?.key else { return }
        stashEditorState(for: [id])
        editors[id] = nil
    }

    func checkCapturePermission() {
        guard let output else {
            captureCheck = .failed("Connect an audio output to test system audio capture.")
            return
        }
        if case .processing = playback {
            captureCheck = .verified
            return
        }
        recoveryAttempted = false
        startCheck(output, explicit: true)
    }

    func openCaptureSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    func suspendForSleep() {
        guard !suspendedForSleep else { return }
        suspendedForSleep = true
        captureVerified = false
        captureCheck = .idle
        setPlayback(.native)
    }

    func resumeAfterWake() {
        guard suspendedForSleep else { return }
        suspendedForSleep = false
        recoveryAttempted = false
        refreshOutput()
        refreshDevices()
        updatePlayback()
    }

    func shutdown() {
        suspendedForSleep = true
        presetUpgrade?.cancel()
        audioApplications.stopWatching()
        stopWatchingOutputs()
        stashEditorState(for: Array(editors.keys))
        heartbeat?.invalidate()
        heartbeat = nil
        setPlayback(.native)
        for runtime in effectsByOutput.values { runtime.invalidate() }
        effectsByOutput.removeAll()
        pendingCleanup.removeAll { $0.stop() }
    }

    private func tick() {
        guard !suspendedForSleep else { return }
        refreshOutput()
        if Date().timeIntervalSince(lastDeviceScan) >= 2 { refreshDevices() }
        scanAudioApplications()
        refreshOutputVolumes()
        stashEditorState(for: Array(editors.keys))
        for runtime in effectsByOutput.values { runtime.chain.reclaim() }
        if !pendingCleanup.isEmpty {
            pendingCleanup.removeAll { $0.stop() }
            if pendingCleanup.isEmpty { updatePlayback() }
        }
        var effectFailed = false
        for (uid, runtime) in effectsByOutput {
            for (id, slot) in runtime.slots {
                guard let effect = slot.effect.unit else { continue }
                let status = effect.stage.failure.load(ordering: .relaxed)
                if status != noErr, !effect.reportedRenderFailure {
                    effect.reportedRenderFailure = true
                    setEffectIssue("Render failed (\(status)). Toggle bypass to retry.", slot: id, deviceUID: uid)
                    effectFailed = true
                }
            }
        }
        if effectFailed { updatePlayback() }

        switch playback {
        case .checking(let route, let signal, let explicit, let started):
            if route.hasIOFailure {
                setPlayback(.failed("Core Audio changed the capture format."))
            } else if signal.received.load(ordering: .relaxed) {
                captureVerified = true
                captureCheck = .verified
                setPlayback(.native)
                updatePlayback()
                if explicit, case .native = playback, storageError == nil {
                    status = "System audio capture is working"
                }
            } else if explicit, Date().timeIntervalSince(started) > 5 {
                setPlayback(.failed("No audio captured. Play something or check System Audio Recording permission."))
            } else if Date().timeIntervalSince(started) > 15 {
                status = storageError ?? "Waiting for system audio. Check permission if audio is playing."
            }
        case .processing:
            checkRunningRoutes()
        case .native, .startingCheck, .failed:
            break
        }
    }

    private func refreshOutput() {
        let next = try? currentOutput()
        guard next != output else { return }
        let previousUID = currentDeviceUID
        let followsOutput = editingDeviceUID == nil || editingDeviceUID == previousUID
        closeEditors(for: Set([previousUID, next?.uid].compactMap { $0 }))
        setPlayback(.native, keepAppPlaybackMuted: next != nil && isEnabled && captureVerified)
        output = next
        currentDeviceUID = next?.uid
        outputName = next?.name ?? "No audio output"
        rejectedOutputs.removeAll()
        refreshDevices(updateRoute: false)
        scanAudioApplications(updateRoute: false)
        if followsOutput { editingDeviceUID = next?.uid }
        repairEditingDevice()
        switch captureCheck {
        case .checking, .failed: captureCheck = .idle
        case .idle, .verified: break
        }
        recoveryAttempted = false
        updatePlayback()
    }

    private func synchronizeEffects(system: OutputDevice, pinned: Set<String>) {
        var devices = Dictionary(uniqueKeysWithValues: connected.lazy
            .filter { pinned.contains($0.uid) }
            .map { ($0.uid, $0) })
        devices[system.uid] = system
        let retired = effectsByOutput.keys.filter { uid in
            guard let old = effectsByOutput[uid] else { return false }
            return devices[uid] != old.output || old.isSystemOutput != (uid == system.uid)
        }
        for uid in retired {
            closeEditors(for: [uid])
            effectsByOutput.removeValue(forKey: uid)?.invalidate()
            effectIssues[uid] = nil
        }
        for (uid, device) in devices where effectsByOutput[uid] == nil {
            closeEditors(for: [uid])
            let isSystem = uid == system.uid
            effectsByOutput[uid] = OutputEffects(output: device, isSystemOutput: isSystem,
                                                 chain: isSystem ? systemChain : RenderChain())
        }
        for runtime in effectsByOutput.values { reconcileEffects(runtime) }
    }

    private func reconcileEffects(_ runtime: OutputEffects) {
        let uid = runtime.output.uid
        let slots = profiles[uid]?.slots ?? []
        let ids = Set(slots.filter { $0.migrationIssue == nil }.map(\.id))
        for id in runtime.slots.keys.filter({ !ids.contains($0) }) { runtime.remove(id) }

        var active: [LiveEffect] = []
        for slot in slots where slot.migrationIssue == nil {
            let layout = slot.component == .airwaveSpatial && !slot.isBypassed && active.isEmpty
                ? runtime.surroundLayout : nil
            if let prepared = runtime.slots[slot.id] {
                if prepared.layout != layout, !slot.isBypassed {
                    if let live = prepared.effect.unit {
                        do {
                            let state = try live.saveState(previous: slot.state)
                            if state != slot.state, let index = slots.firstIndex(where: { $0.id == slot.id }) {
                                profiles[uid]?.slots[index].state = state
                                persistProfiles()
                            }
                        } catch {
                            setEffectIssue("Audio Unit settings could not be saved.", slot: slot.id, deviceUID: uid)
                            continue
                        }
                    }
                    closeEditor(slot.id)
                    runtime.remove(slot.id)
                } else if !slot.isBypassed, let live = prepared.effect.unit,
                          live.stage.failure.load(ordering: .relaxed) == noErr {
                    active.append(live)
                }
            }
            if runtime.slots[slot.id] == nil {
                prepareEffect(effectSlot(slot.id, for: uid) ?? slot, layout: layout, runtime: runtime)
            }
        }
        runtime.replaceChain(with: active)
    }

    private func prepareEffect(_ slot: EffectSlot, layout: InputLayout?, runtime: OutputEffects) {
        let device = runtime.output
        guard components.contains(where: { $0.id == slot.component }) else {
            runtime.slots[slot.id] = OutputEffects.Slot(layout: layout, effect: .failed)
            setEffectIssue("Audio Unit unavailable. Install it and rescan.", slot: slot.id, deviceUID: device.uid)
            return
        }
        setEffectIssue(nil, slot: slot.id, deviceUID: device.uid)
        let token = UUID()
        let isSystemOutput = runtime.isSystemOutput
        let task = Task { [weak self, weak runtime, instantiate = effectCatalog.instantiate] in
            let result: OutputEffects.Effect
            var issue: String?
            do {
                let effect = try await LiveEffect.load(
                    slot, sampleRate: device.sampleRate, maximumFrames: SystemAudioRoute.maximumFrames,
                    spatialLayout: layout, equalizerOutput: (
                        uid: device.uid, name: device.name,
                        channelCount: isSystemOutput ? device.capturedChannelCount : 2
                    ), instantiate: instantiate
                )
                result = .loaded(effect)
            } catch {
                result = .failed
                issue = error.localizedDescription
            }
            guard let self, let runtime, !Task.isCancelled, self.effectsByOutput[device.uid] === runtime,
                  case .loading(let current, _) = runtime.slots[slot.id]?.effect, current == token else { return }
            runtime.slots[slot.id]?.effect = result
            self.setEffectIssue(issue, slot: slot.id, deviceUID: device.uid)
            self.updatePlayback()
        }
        runtime.slots[slot.id] = OutputEffects.Slot(layout: layout, effect: .loading(token, task))
    }

    private func setEffectIssue(_ issue: String?, slot: UUID, deviceUID: String) {
        guard effectIssues[deviceUID]?[slot] != issue else { return }
        effectIssues[deviceUID, default: [:]][slot] = issue
    }

    private func scanAudioApplications(updateRoute: Bool = true) {
        if let apps = audioApplications.scan(output: output) { mixer.update(apps) }
        refreshMixerRows(updateRoute: updateRoute)
    }

    private func refreshMixerRows(updateRoute: Bool = true) {
        let rows = mixer.rows
        if rows != mixerRows { mixerRows = rows }
        if updateRoute { updatePlayback() }
    }

    private func refreshOutputVolumes() {
        var levels: [String: Double] = [:]
        for device in connected {
            levels[device.uid] = OutputDeviceVolume.read(from: device)?.level
        }
        if levels != outputVolumes { outputVolumes = levels }
    }

    private func updatePlayback() {
        guard !suspendedForSleep, pendingCleanup.isEmpty else { return }
        guard let output else {
            setPlayback(.native)
            for runtime in effectsByOutput.values { runtime.invalidate() }
            effectsByOutput.removeAll()
            status = storageError ?? "Connect an audio output"
            return
        }
        let unavailable = rejectedOutputs.compactMap { $0.value.shouldRetry ? nil : $0.key }
        let available = Set(outputDevices.lazy.filter(\.canRouteApps).map(\.id)).subtracting(unavailable)
        let routing = mixer.routing(to: available, systemOutputUID: output.uid)
        synchronizeEffects(system: output, pinned: Set(routing.pinned.keys))
        guard let systemEffects = effectsByOutput[output.uid] else { return }
        let outputChannels = profiles[output.uid]?.outputChannels
        guard isEnabled, systemEffects.hasEffects || mixer.requiresRouting || outputChannels != nil else {
            switch playback {
            case .startingCheck(true), .checking(_, _, true, _): return
            default: break
            }
            setPlayback(.native)
            let loading = systemEffects.slots.values.contains {
                if case .loading = $0.effect { return true }
                return false
            }
            status = storageError ?? (isEnabled && loading ? "Loading Audio Units…" : "Normal macOS playback")
            return
        }
        guard verificationStartup == nil else { return }
        switch playback {
        case .startingCheck, .checking, .failed: return
        case .native, .processing: break
        }
        guard captureVerified else {
            startCheck(output, explicit: false)
            return
        }

        let pinnedRoutes = routing.pinned
        let previouslyMuted = appPlaybackMute.processIDs
        let localProcesses = Set(routing.system.flatMap(\.processIDs))
        let exclusions = Set(pinnedRoutes.values.flatMap { $0.flatMap(\.processIDs) })
            .union(previouslyMuted.subtracting(localProcesses))
        let primary = PlaybackRouteConfiguration(output: output, sources: routing.system, includeRemainder: true,
                                                 excludedProcessIDs: exclusions, outputChannels: outputChannels)

        appPlaybackMute.update(previouslyMuted.union(routing.adjustedProcessIDs))
        defer {
            let renderedProcesses = Set(routes.values.flatMap { $0.configuration.sources.flatMap(\.processIDs) })
            appPlaybackMute.update(routing.adjustedProcessIDs.intersection(renderedProcesses))
        }

        for (uid, running) in routes where uid != output.uid {
            let oldProcesses = Set(running.configuration.sources.flatMap(\.processIDs))
            let newProcesses = Set(pinnedRoutes[uid, default: []].flatMap(\.processIDs))
            if newProcesses.isEmpty || !oldProcesses.isSubset(of: newProcesses) { retireRoute(uid) }
        }
        guard pendingCleanup.isEmpty, primary != rejectedSystemRoute else { return }
        do {
            try applyRoute(primary, effects: systemEffects)
            guard pendingCleanup.isEmpty else { return }
            rejectedSystemRoute = nil
        } catch {
            if routes[output.uid] != nil {
                rejectedSystemRoute = primary
                status = "Mixer couldn’t update. \(error.localizedDescription)"
            } else {
                setPlayback(.failed(error.localizedDescription))
            }
            return
        }
        for uid in pinnedRoutes.keys.sorted() {
            let sources = pinnedRoutes[uid, default: []]
            guard let runtime = effectsByOutput[uid] else { continue }
            let configuration = PlaybackRouteConfiguration(output: runtime.output, sources: sources,
                                                           includeRemainder: false, excludedProcessIDs: [],
                                                           outputChannels: profiles[uid]?.outputChannels)
            do {
                try applyRoute(configuration, effects: runtime)
                guard pendingCleanup.isEmpty else { return }
                if rejectedOutputs[uid] != nil { rejectedOutputs[uid] = nil }
            } catch {
                rejectPinnedRoute(uid, output: runtime.output)
                return
            }
        }
        playback = .processing
        if captureCheck != .verified { captureCheck = .verified }
        let nextStatus = storageError ?? (!systemEffects.hasEffects && !mixer.requiresRouting ? "Routing audio" : "Processing system audio")
        if status != nextStatus { status = nextStatus }
    }

    private func applyRoute(_ configuration: PlaybackRouteConfiguration, effects runtime: OutputEffects) throws {
        let uid = configuration.output.uid
        if var previous = routes[uid] {
            if previous.configuration == configuration { return }
            if previous.configuration.output == configuration.output,
               previous.configuration.outputChannels == configuration.outputChannels {
                do {
                    if try previous.route.retarget(to: configuration.sources, excluding: configuration.excludedProcessIDs) {
                        previous.configuration = configuration
                        routes[uid] = previous
                        return
                    }
                } catch {
                    retireRoute(uid)
                    guard pendingCleanup.isEmpty else { return }
                }
            }
        }
        let route = try makePlaybackRoute(configuration, runtime.chain)
        retireRoute(uid)
        guard pendingCleanup.isEmpty else { return }
        try start(route)
        routes[uid] = LiveRoute(route: route, configuration: configuration,
                                lastCallbacks: runtime.chain.callbacks.load(ordering: .relaxed))
    }

    private func retireRoute(_ uid: String) {
        guard let running = routes.removeValue(forKey: uid) else { return }
        if !running.route.stop() { pendingCleanup.append(running.route) }
    }

    private func rejectPinnedRoute(_ uid: String, output: OutputDevice) {
        retireRoute(uid)
        let failures = (rejectedOutputs[uid]?.failures ?? 0) + 1
        let retryAfter = failures < 3 ? Date().addingTimeInterval(failures == 1 ? 2 : 6) : nil
        rejectedOutputs[uid] = RouteRejection(output: output, failures: failures, retryAfter: retryAfter)
        updatePlayback()
    }

    private func checkRunningRoutes() {
        for (uid, running) in routes {
            guard let runtime = effectsByOutput[uid] else { continue }
            let callbacks = runtime.chain.callbacks.load(ordering: .relaxed)
            if running.route.hasIOFailure ||
                (callbacks == running.lastCallbacks && Date().timeIntervalSince(running.lastCallbackTime) > 3) {
                if running.configuration.includeRemainder {
                    restartInterruptedRoute()
                } else {
                    rejectPinnedRoute(uid, output: running.configuration.output)
                }
                return
            }
            if callbacks != running.lastCallbacks {
                routes[uid]?.lastCallbacks = callbacks
                routes[uid]?.lastCallbackTime = Date()
            }
        }
    }

    private func startCheck(_ output: OutputDevice, explicit: Bool) {
        if case .startingCheck = playback {
            if explicit {
                playback = .startingCheck(explicit: true)
                captureCheck = .checking
                status = "Checking system audio capture…"
            }
            return
        }
        guard verificationStartup == nil else {
            if explicit { captureCheck = .failed("Wait for the audio route to recover, then test again.") }
            return
        }
        setPlayback(.native)
        guard pendingCleanup.isEmpty else {
            if explicit { captureCheck = .failed("Wait for the audio route to recover, then test again.") }
            return
        }
        if explicit { captureCheck = .checking }
        playback = .startingCheck(explicit: explicit)
        status = explicit ? "Checking system audio capture…" : "Starting system audio capture…"

        let signal = CaptureSignal()
        let channels = profiles[output.uid]?.outputChannels
        let worker = Task.detached(priority: .userInitiated) { [makeVerificationRoute] () -> VerificationStart in
            var route: SystemAudioRoute?
            do {
                try Task.checkCancellation()
                let created = try makeVerificationRoute(output, channels, signal.inspect)
                route = created
                try Task.checkCancellation()
                try created.start()
                try Task.checkCancellation()
                return .started(created)
            } catch {
                let cleanup = route.flatMap { $0.stop() ? nil : $0 }
                return .failed(error.localizedDescription, cleanup: cleanup)
            }
        }
        verificationStartup = worker
        Task { [weak self] in
            let result = await worker.value
            guard let self, case .startingCheck(let explicit) = self.playback else {
                if result.route != nil {
                    let released = await Task.detached { result.route?.stop() ?? true }.value
                    if !released, let route = result.route { self?.pendingCleanup.append(route) }
                }
                self?.verificationStartup = nil
                self?.updatePlayback()
                return
            }
            self.verificationStartup = nil
            switch result {
            case .started(let route):
                self.playback = .checking(route, signal, explicit: explicit, started: Date())
                self.status = explicit ? "Checking system audio capture…" : "Play audio to enable processing"
                if explicit {
                    self.probeSound = NSSound(contentsOfFile: "/System/Library/Sounds/Pop.aiff", byReference: true)
                    self.probeSound?.volume = 0.18
                    self.probeSound?.play()
                }
            case .failed(let reason, let cleanup):
                if let cleanup { self.pendingCleanup.append(cleanup) }
                self.setPlayback(.failed(reason))
            }
        }
    }

    private func restartInterruptedRoute() {
        let message = "System audio stopped reaching the host."
        if recoveryAttempted {
            setPlayback(.failed(message))
            return
        }
        recoveryAttempted = true
        captureVerified = false
        setPlayback(.native)
        updatePlayback()
    }

    private func start(_ route: SystemAudioRoute) throws {
        do {
            try route.start()
        } catch {
            if !route.stop() { pendingCleanup.append(route) }
            throw error
        }
    }

    private func setPlayback(_ next: Playback, keepAppPlaybackMuted: Bool = false) {
        if case .startingCheck = playback { verificationStartup?.cancel() }
        if case .failed(let reason) = next {
            captureCheck = .failed(reason)
        } else if captureCheck == .checking {
            switch playback {
            case .startingCheck(true), .checking(_, _, true, _): captureCheck = .idle
            default: break
            }
        }
        if let route = playback.route, !route.stop() { pendingCleanup.append(route) }
        for uid in Array(routes.keys) { retireRoute(uid) }
        if !keepAppPlaybackMuted || !pendingCleanup.isEmpty { appPlaybackMute.update([]) }
        probeSound?.stop()
        probeSound = nil
        playback = next
        rejectedSystemRoute = nil
        if !pendingCleanup.isEmpty {
            status = "Recovering the system audio route…"
        } else if case .failed(let reason) = next {
            status = reason
        }
    }

    private func startWatchingOutputs() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, !self.suspendedForSleep else { return }
                self.refreshOutput()
                self.refreshDevices()
            }
        }
        outputListener = listener
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = HAL.address(selector)
            if AudioObjectAddPropertyListenerBlock(system, &address, .main, listener) == noErr {
                observedOutputProperties.append(selector)
            }
        }
    }

    private func stopWatchingOutputs() {
        guard let outputListener else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in observedOutputProperties {
            var address = HAL.address(selector)
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, outputListener)
        }
        observedOutputProperties.removeAll()
        self.outputListener = nil
    }

    private func refreshDevices(updateRoute: Bool = true) {
        lastDeviceScan = Date()
        var seen: Set<String> = []
        var devices = availableOutputs().filter { seen.insert($0.uid).inserted }
        if let output {
            if let index = devices.firstIndex(where: { $0.uid == output.uid }) {
                devices[index] = output
            } else {
                devices.append(output)
            }
        }
        let changed = connected != devices
        let inventoryChanged = changed && (connected.count != devices.count ||
            devices.contains { connectedDevice($0.uid) != $0 })
        if changed { connected = devices }
        if inventoryChanged {
            rejectedOutputs = rejectedOutputs.filter { connectedDevice($0.key) == $0.value.output }
            refreshOutputVolumes()
        }

        var updated = profiles
        for device in devices where updated[device.uid] != nil {
            updated[device.uid]?.name = device.name
            updated[device.uid]?.sampleRate = device.sampleRate
        }
        if updated != profiles {
            profiles = updated
            persistProfiles()
        }
        repairEditingDevice()
        if inventoryChanged, updateRoute { updatePlayback() }
    }

    private func repairEditingDevice() {
        if let uid = editingDeviceUID, connectedDevice(uid) != nil || profiles[uid] != nil || uid == currentDeviceUID { return }
        editingDeviceUID = currentDeviceUID ?? outputDevices.first?.id
    }

    private func editProfile(_ uid: String, _ changes: (inout [EffectSlot]) -> Void) {
        let device = connectedDevice(uid)
        var profile = profiles[uid] ?? DeviceProfile(name: device?.name ?? uid, sampleRate: device?.sampleRate, slots: [])
        changes(&profile.slots)
        profiles[uid] = profile
        persistProfiles()
        updatePlayback()
    }

    private func closeEditor(_ id: UUID) {
        openingEditors[id] = nil
        editors[id]?.window.close()
    }

    private func closeEditors(for devices: Set<String>) {
        editors.values.filter { devices.contains($0.deviceUID) }.forEach { $0.window.close() }
        for uid in devices {
            for slot in profiles[uid]?.slots ?? [] { openingEditors[slot.id] = nil }
        }
    }

    private func stashEditorState(for ids: [UUID]) {
        var updated = profiles
        var recoveredActiveEffect = false
        for id in ids {
            guard let editor = editors[id], let index = updated[editor.deviceUID]?.slots.firstIndex(where: { $0.id == id }),
                  let previousSlot = updated[editor.deviceUID]?.slots[index] else { continue }
            do {
                let state = try editor.effect.saveState(previous: previousSlot.state)
                guard state != previousSlot.state else { continue }
                var slot = previousSlot
                if slot.migrationIssue != nil {
                    guard let state,
                          let document = try PropertyListSerialization.propertyList(from: state, format: nil) as? [String: Any],
                          PresetDocument.hasSelection(document, for: slot.component) else { continue }
                    slot.migrationIssue = nil
                    slot.isBypassed = false
                    if let runtime = effectsByOutput[editor.deviceUID] {
                        runtime.remove(id)
                        runtime.slots[id] = OutputEffects.Slot(layout: editor.spatialLayout, effect: .loaded(editor.effect))
                        setEffectIssue(nil, slot: id, deviceUID: editor.deviceUID)
                        recoveredActiveEffect = true
                    }
                }
                slot.state = state
                updated[editor.deviceUID]?.slots[index] = slot
            } catch {
                let issue = "Audio Unit settings could not be saved."
                setEffectIssue(issue, slot: id, deviceUID: editor.deviceUID)
            }
        }
        if updated != profiles {
            profiles = updated
            persistProfiles()
        }
        if recoveredActiveEffect { Task { [weak self] in self?.updatePlayback() } }
    }

    private func persistProfiles() {
        guard !storageReadOnly else { status = storageError ?? status; return }
        do {
            try store.save(profiles)
            storageError = nil
        } catch {
            storageError = "The effect chains could not be saved."
            status = storageError ?? status
        }
    }

}

private final class CaptureSignal: Sendable {
    let received = Atomic<Bool>(false)

    func inspect(
        _ time: UnsafePointer<AudioTimeStamp>, _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>,
        _ outputLeft: UnsafeMutablePointer<Float>, _ outputRight: UnsafeMutablePointer<Float>, _ frames: UInt32
    ) {
        if !received.load(ordering: .relaxed) {
            for index in 0..<Int(frames) where abs(left[index]) > 0.0001 || abs(right[index]) > 0.0001 {
                received.store(true, ordering: .relaxed)
                break
            }
        }
        let bytes = Int(frames) * MemoryLayout<Float>.size
        memset(outputLeft, 0, bytes)
        memset(outputRight, 0, bytes)
    }
}

private struct ParameterEditor: View {
    let unit: AUAudioUnit

    var body: some View {
        let parameters = unit.parameterTree?.allParameters ?? []
        if parameters.isEmpty {
            Text("This Audio Unit has no editable controls.")
                .padding(24)
        } else {
            Form {
                ForEach(parameters, id: \.address) { parameter in
                    ParameterControl(parameter: parameter)
                }
            }
            .formStyle(.grouped)
            .frame(minWidth: 350, minHeight: 230)
        }
    }
}

private struct ParameterControl: View {
    let parameter: AUParameter
    @State private var value: AUValue

    init(parameter: AUParameter) {
        self.parameter = parameter
        _value = State(initialValue: parameter.value)
    }

    var body: some View {
        if let strings = parameter.valueStrings, !strings.isEmpty {
            Picker(parameter.displayName, selection: $value) {
                ForEach(Array(strings.enumerated()), id: \.offset) { index, title in
                    Text(title).tag(parameter.minValue + AUValue(index))
                }
            }
            .onChange(of: value) { _, newValue in parameter.value = newValue }
        } else if parameter.minValue < parameter.maxValue {
            LabeledContent(parameter.displayName) {
                HStack {
                    Slider(value: $value, in: parameter.minValue...parameter.maxValue) {
                        Text(parameter.displayName)
                    }
                    Text(formattedValue)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 52, alignment: .trailing)
                }
                .onChange(of: value) { _, newValue in parameter.value = newValue }
            }
        } else {
            LabeledContent(parameter.displayName, value: formattedValue)
        }
    }

    private var formattedValue: String {
        var displayed = value
        return parameter.string(fromValue: &displayed)
    }
}
