import Combine
import AVFoundation
import CoreAudioKit
import SwiftUI
import Synchronization

struct HostDeviceTarget: Identifiable, Equatable {
    let id, name: String
    let isCurrent: Bool
    let device: OutputDevice?
    let outputChannels: StereoOutputChannels?
    var isConnected: Bool { device != nil }
    var canRouteApps: Bool { device?.canRouteApps == true }
    var outputChannelCount: Int { device?.routing?.outputChannelCount ?? 0 }
    var preferredOutputChannels: StereoOutputChannels? { device?.routing?.preferredStereoChannels }
}

enum CaptureCheckStatus: Equatable {
    case idle, checking, verified
    case failed(String)
}

struct HostProcessingNotice {
    let message: String
    var captureFailure = false
}

@MainActor final class HostController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private var output: OutputDevice?
    @Published private(set) var components: [EffectComponent] = []
    @Published private(set) var isEnabled = true
    @Published private(set) var editingDeviceUID: String?
    @Published private(set) var captureCheck: CaptureCheckStatus = .idle
    @Published private(set) var mixerRows: [AppMixerRow] = []
    @Published private(set) var outputVolumes: [String: Double] = [:]
    @Published private var profiles: [String: DeviceProfile] = [:]
    @Published private var connected: [OutputDevice] = []
    private enum Playback {
        case native, processing, failed
        case checking(SystemAudioRoute, CaptureSignal, Date, NSSound?)
    }

    private let store: ProfileStore, defaults: UserDefaults
    private let presetLibrary: PresetMigrationStore?, migrationWarning: String?
    @Published private var presetUpgradeWarning: String?
    private var presetUpgrade: Task<Void, Never>?
    private let currentOutput: () throws -> OutputDevice
    private let availableOutputs: () -> [OutputDevice]
    private let systemChain = RenderChain()
    private let effectCatalog: EffectCatalog
    private let mixer: AppMixer
    private let appPlaybackMute = SystemAudioRoute.AppPlaybackMute()
    private let audioApplications = AudioApplicationCatalog()
    private typealias LiveRoute = (route: SystemAudioRoute, configuration: PlaybackRouteConfiguration,
                                   lastCallbacks: UInt64, lastCallbackTime: Date)
    private struct RouteRejection {
        let output: OutputDevice, failures: Int
        let retryAfter: Date?
        var shouldRetry: Bool { retryAfter.map { $0 <= Date() } ?? false }
    }

    private var routes: [String: LiveRoute] = [:]
    @Published private var rejectedOutputs: [String: RouteRejection] = [:]
    @Published private var rejectedSystemRoute: (configuration: PlaybackRouteConfiguration, reason: String)?
    private var lastDeviceScan = Date.distantPast
    private var outputObservation, processObservation: HAL.Observation?
    private var suspendedForSleep = false
    @Published private var storageError: String?
    private var storageReadOnly = false
    private var effectsByOutput: [String: (plan: PlaybackRouteConfiguration, chain: RenderChain)] = [:]
    private var playback: Playback = .native
    private var verificationStartup: Task<Void, Never>?
    @Published private var pendingCleanup: [SystemAudioRoute] = []
    private var captureVerified = false, recoveryAttempted = false
    private var heartbeat: Timer?
    private struct SlotKey: Hashable { let uid: String, id: UUID }
    private struct Session {
        let layout: InputLayout?
        var effect: LiveEffect?
        var task: Task<Void, Never>?
        var window: NSWindow?
        var issue: String?
        var failed: Bool { task == nil && effect == nil }
        var renderStatus: OSStatus { effect?.stage.failure.load(ordering: .relaxed) ?? noErr }
    }
    @Published private var sessions: [SlotKey: Session] = [:]

    init(store: ProfileStore = ProfileStore(), defaults: UserDefaults = .standard,
        presetLibrary: PresetMigrationStore? = nil, migrationWarning: String? = nil,
        currentOutput: @escaping () throws -> OutputDevice = SystemAudioRoute.currentOutput,
        availableOutputs: @escaping () -> [OutputDevice] = SystemAudioRoute.availableOutputs,
        effectCatalog: EffectCatalog = EffectCatalog()) {
        self.store = store
        self.defaults = defaults
        self.presetLibrary = presetLibrary
        self.migrationWarning = migrationWarning
        self.currentOutput = currentOutput
        self.availableOutputs = availableOutputs
        self.effectCatalog = effectCatalog
        mixer = AppMixer(defaults: defaults)
        super.init()
        if defaults.object(forKey: "ProcessingEnabled") != nil { isEnabled = defaults.bool(forKey: "ProcessingEnabled") }
        do {
            let saved = try store.load()
            profiles = saved.mapValues { profile in
                var upgraded = profile
                for index in upgraded.slots.indices { upgraded.slots[index].upgrade() }
                return upgraded
            }
            if profiles != saved { persistProfiles() }
        } catch {
            storageReadOnly = true
            storageError = "Saved chains could not be read. Their file is preserved."
        }
        rescan()
        refreshHardware()
        outputObservation = HAL.Observation([kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice]) {
            [weak self] in self?.refreshHardware()
        }
        processObservation = HAL.Observation([kAudioHardwarePropertyProcessObjectList]) { [weak self] in
            self?.scanAudioApplications()
        }
        heartbeat = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if let heartbeat { RunLoop.main.add(heartbeat, forMode: .common) }
    }

    func rescan() {
        components = effectCatalog.list()
        startPresetUpgrade()
        for (id, session) in sessions {
            if session.failed { sessions[id] = nil }
            else if session.issue != nil { sessions[id]?.issue = nil }
        }
        rejectedOutputs.removeAll()
        if rejectedSystemRoute != nil { rejectedSystemRoute = nil }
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
    var outputName: String { output?.name ?? "No audio output" }
    var outputDevices: [HostDeviceTarget] {
        let offline = Set(profiles.keys).subtracting(connected.map(\.uid))
        return (connectedOutputDevices + offline.map { deviceTarget($0, device: nil) }).sorted { lhs, rhs in
            if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent }
            if lhs.isConnected != rhs.isConnected { return lhs.isConnected }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }
    var connectedOutputDevices: [HostDeviceTarget] { connected.map { deviceTarget($0.uid, device: $0) } }
    private func deviceTarget(_ uid: String, device: OutputDevice?) -> HostDeviceTarget {
        let profile = profiles[uid]
        return HostDeviceTarget(id: uid, name: device?.name ?? profile?.name ?? uid, isCurrent: uid == output?.uid,
                                device: device, outputChannels: profile?.outputChannels)
    }
    private func connectedDevice(_ uid: String) -> OutputDevice? { connected.first { $0.uid == uid } }
    var editingSlots: [EffectSlot] { editingDeviceUID.flatMap { profiles[$0]?.slots } ?? [] }
    func effectSlot(_ id: UUID, for deviceUID: String) -> EffectSlot? { profiles[deviceUID]?.slots.first { $0.id == id } }
    var editingSlotIssues: [UUID: String] {
        guard let uid = editingDeviceUID else { return [:] }
        var issues: [UUID: String] = [:]
        for slot in editingSlots {
            issues[slot.id] = sessions[SlotKey(uid: uid, id: slot.id)]?.issue
            if let issue = slot.migrationIssue {
                issues[slot.id] = issues[slot.id].map { "\(issue) \($0)" } ?? issue
            } else if issues[slot.id] == nil, !components.contains(where: { $0.id == slot.component }) {
                issues[slot.id] = "Audio Unit unavailable. Install it and rescan."
            }
        }
        return issues
    }

    func selectEditingDevice(_ uid: String) {
        guard connectedDevice(uid) != nil || profiles[uid] != nil else { return }
        editingDeviceUID = uid
    }

    func configureOutput(for uid: String, channels: StereoOutputChannels?) throws {
        guard profiles[uid]?.outputChannels != channels else { return }
        if let channels {
            guard let output = connectedDevice(uid)?.routing else {
                throw SystemAudioRouteError.unsupportedOutput("Connect this output to configure its channels.")
            }
            _ = try output.capture(destination: channels)
        }
        var updated = profiles
        updated[uid, default: newProfile(uid)].outputChannels = channels
        guard !storageReadOnly else {
            throw SystemAudioRouteError.unsupportedOutput(storageError ?? "Saved chains cannot be written.")
        }
        try store.save(updated)
        profiles = updated
        storageError = nil
        rejectedOutputs[uid] = nil
        if rejectedSystemRoute != nil { rejectedSystemRoute = nil }
        recoveryAttempted = false
        if uid == output?.uid, case .failed = playback { setPlayback(.native) }
        updatePlayback()
    }

    func selectCurrentOutputForEditing() {
        if let output { editingDeviceUID = output.uid }
    }
    @discardableResult func addEditing(_ component: EffectComponent) -> Bool {
        guard let uid = editingDeviceUID else { return false }
        editProfile(uid) { $0.append(EffectSlot(component)) }
        return true
    }

    func removeEditing(_ id: UUID) {
        guard let uid = editingDeviceUID, effectSlot(id, for: uid) != nil else { return }
        discard(SlotKey(uid: uid, id: id))
        editProfile(uid) { $0.removeAll { $0.id == id } }
    }

    func moveEditing(from indices: IndexSet, to destination: Int) {
        guard let uid = editingDeviceUID, destination >= 0, destination <= editingSlots.count,
              indices.allSatisfy({ editingSlots.indices.contains($0) }) else { return }
        editProfile(uid) { $0.move(fromOffsets: indices, toOffset: destination) }
    }

    func setEditingBypass(_ id: UUID, _ bypassed: Bool) {
        if let uid = editingDeviceUID { setBypass(id, bypassed, for: uid) }
    }
    func setBypass(_ id: UUID, _ bypassed: Bool, for deviceUID: String) {
        guard let deviceSlots = profiles[deviceUID]?.slots, let index = deviceSlots.firstIndex(where: { $0.id == id }),
              deviceSlots[index].migrationIssue == nil else { return }
        let key = SlotKey(uid: deviceUID, id: id)
        if !bypassed, let session = sessions[key], session.failed || session.renderStatus != noErr { discard(key) }
        editProfile(deviceUID) { $0[index].isBypassed = bypassed }
    }

    func resetEffects(for uid: String) {
        guard uid == output?.uid || connectedDevice(uid) != nil,
              let profile = profiles[uid], !profile.slots.isEmpty else { return }
        discardSessions(for: uid)
        editProfile(uid) { $0.removeAll() }
    }

    func removeSavedProfile(for uid: String) {
        guard uid != output?.uid, connectedDevice(uid) == nil, profiles[uid] != nil else { return }
        discardSessions(for: uid)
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

    func setAppOutput(_ uid: String?, for id: String) {
        var pin: AppMixerOutput?
        if let uid {
            guard let device = connectedDevice(uid), device.canRouteApps else { return }
            rejectedOutputs[uid] = nil
            pin = AppMixerOutput(uid: uid, name: device.name)
        }
        updateMixer { $0.setOutput(pin, for: id) }
    }

    func setOutputVolume(_ level: Double, for uid: String) {
        defer { refreshOutputVolumes() }
        guard let device = connectedDevice(uid), let volume = OutputDeviceVolume.read(from: device) else { return }
        try? volume.setLevel(level)
    }

    func appOutputFallback(for row: AppMixerRow) -> String? {
        guard isEnabled, let pin = row.output,
              connectedDevice(pin.uid)?.canRouteApps != true || rejectedOutputs[pin.uid] != nil else { return nil }
        return output?.name
    }

    var processingNotice: HostProcessingNotice? {
        guard pendingCleanup.isEmpty else { return nil }
        if case .failed(let reason) = captureCheck { return .init(message: reason, captureFailure: true) }
        let warning = storageError ?? migrationWarning ?? presetUpgradeWarning ?? rejectedSystemRoute?.reason
        return warning.map { .init(message: $0) }
    }

    func openEditingEditor(_ id: UUID) {
        guard let uid = editingDeviceUID, let slot = effectSlot(id, for: uid) else { return }
        let key = SlotKey(uid: uid, id: id)
        if let window = sessions[key]?.window { return window.makeKeyAndOrderFront(nil) }
        let runtime = effectsByOutput[uid]?.plan, session = sessions[key]
        guard session?.task == nil, runtime == nil || slot.migrationIssue != nil || session?.effect != nil else { return }
        load(slot, for: uid, layout: session?.effect == nil ? runtime?.surroundLayout : session?.layout, editing: true)
    }

    private func load(_ slot: EffectSlot, for uid: String, layout: InputLayout?, editing: Bool) {
        let runtime = effectsByOutput[uid]?.plan, device = runtime?.output ?? connectedDevice(uid)
        let key = SlotKey(uid: uid, id: slot.id)
        let live = sessions[key]?.effect, profile = profiles[uid]
        let channels = !editing && runtime?.includeRemainder == false ? 2 : device?.capturedChannelCount
        let task = Task { [weak self, instantiate = effectCatalog.instantiate] in
            if editing && slot.component.isBuiltIn { await self?.presetUpgrade?.value }
            guard !Task.isCancelled else { return }
            do {
                let effect = if let live { live } else {
                    try await LiveEffect.load(slot, sampleRate: device?.sampleRate ?? profile?.sampleRate ?? 48_000,
                        maximumFrames: SystemAudioRoute.maximumFrames, spatialLayout: layout,
                        equalizerOutput: (uid, device?.name ?? profile?.name ?? uid, channels), instantiate: instantiate)
                }
                let custom = editing ? await effect.unit.requestViewController() : nil
                guard let self, !Task.isCancelled else { return }
                self.sessions[key]?.effect = effect
                if editing {
                    let controller = custom ?? NSHostingController(rootView: ParameterEditor(unit: effect.unit))
                    let window = self.makeEditorWindow(controller, slot: slot, deviceUID: uid)
                    window.delegate = self
                    window.center()
                    self.sessions[key]?.window = window
                    window.makeKeyAndOrderFront(nil)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.sessions[key]?.issue = error.localizedDescription
            }
            self?.sessions[key]?.task = nil
            if !editing { self?.updatePlayback() }
        }
        sessions[key] = Session(layout: layout, effect: live, task: task)
    }

    private func makeEditorWindow(_ editor: NSViewController, slot: EffectSlot, deviceUID: String) -> NSWindow {
        let content = editor.view
        let editorSize = [editor.preferredContentSize, content.frame.size].first {
            $0.width >= 240 && $0.height >= 120
        } ?? NSSize(width: 420, height: 300)
        let window = NSWindow(hostTitle: slot.name, size: editorSize)
        window.styleMask.insert(.resizable)
        let container = NSViewController(), root = NSView()
        container.view = root
        container.addChild(editor)
        window.contentViewController = container
        let header = NSHostingView(rootView: HostEditorHeader(host: self, slot: slot, deviceUID: deviceUID))
        header.appearance = NSAppearance(named: .darkAqua)
        let nativeTitlebarHeight = root.bounds.height - window.contentLayoutRect.height
        for view in [header, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: root.trailingAnchor).isActive = true
        }
        header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor).isActive = true
        header.heightAnchor.constraint(equalToConstant: HostEditorHeader.height).isActive = true
        content.topAnchor.constraint(equalTo: header.bottomAnchor).isActive = true
        content.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        window.setContentSize(NSSize(width: editorSize.width, height: editorSize.height + HostEditorHeader.height + nativeTitlebarHeight))
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let key = sessions.first(where: { $0.value.window === window })?.key else { return }
        stashEditorState(for: key)
        sessions[key]?.window = nil
        if effectsByOutput[key.uid] == nil || effectSlot(key.id, for: key.uid)?.migrationIssue != nil {
            if sessions[key]?.issue == nil { sessions[key] = nil }
            else { sessions[key]?.effect = nil }
        }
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
        refreshHardware()
    }

    func shutdown() {
        suspendedForSleep = true
        presetUpgrade?.cancel()
        processObservation = nil
        outputObservation = nil
        stashEditorState()
        heartbeat?.invalidate()
        heartbeat = nil
        setPlayback(.native)
        synchronizeEffects([])
        if !pendingCleanup.isEmpty { pendingCleanup.removeAll { $0.stop() } }
    }

    private func tick() {
        guard !suspendedForSleep else { return }
        if !pendingCleanup.isEmpty { pendingCleanup.removeAll { $0.stop() } }
        refreshHardware(scanDevices: Date().timeIntervalSince(lastDeviceScan) >= 2)
        stashEditorState()
        for runtime in effectsByOutput.values { runtime.chain.reclaim() }
        switch playback {
        case .checking(let route, let signal, let started, _):
            if route.hasIOFailure {
                failPlayback("Core Audio changed the capture format.")
            } else if signal.received.load(ordering: .relaxed) {
                captureVerified = true
                captureCheck = .verified
                setPlayback(.native)
                updatePlayback()
            } else if captureCheck == .checking, Date().timeIntervalSince(started) > 5 {
                failPlayback("No audio captured. Play something or check System Audio Recording permission.")
            }
        case .processing: checkRunningRoutes()
        case .native, .failed: break
        }
    }

    private func refreshHardware(scanDevices: Bool = true) {
        guard !suspendedForSleep else { return }
        let next = try? currentOutput(), changed = next != output
        if changed {
            let followsOutput = editingDeviceUID == nil || editingDeviceUID == output?.uid
            for uid in [output?.uid, next?.uid].compactMap({ $0 }) { discardSessions(for: uid) }
            setPlayback(.native, keepAppPlaybackMuted: next != nil && isEnabled && captureVerified)
            output = next
            if followsOutput { editingDeviceUID = next?.uid }
            rejectedOutputs.removeAll()
            if captureCheck != .verified { captureCheck = .idle }
            recoveryAttempted = false
        }
        if changed || scanDevices { refreshDevices() }
        refreshOutputVolumes()
        scanAudioApplications()
    }

    private func scanAudioApplications() {
        guard !suspendedForSleep else { return }
        updateMixer { mixer in
            if let apps = audioApplications.scan(output: output) { mixer.update(apps) }
        }
    }

    private func synchronizeEffects(_ plans: [PlaybackRouteConfiguration]) {
        for (uid, old) in effectsByOutput where !plans.contains(where: {
            $0.output == old.plan.output && $0.includeRemainder == old.plan.includeRemainder
        }) {
            discardSessions(for: uid)
            effectsByOutput.removeValue(forKey: uid)?.chain.replace(with: [])
        }
        for plan in plans {
            let uid = plan.output.uid
            if effectsByOutput[uid] == nil { discardSessions(for: uid) }
            let chain = effectsByOutput[uid]?.chain ?? (plan.includeRemainder ? systemChain : RenderChain())
            effectsByOutput[uid] = (plan, chain)
            reconcileEffects(plan, chain: chain)
        }
    }

    private func reconcileEffects(_ runtime: PlaybackRouteConfiguration, chain: RenderChain) {
        let uid = runtime.output.uid, slots = profiles[uid]?.slots ?? []
        var active: [LiveEffect] = []
        for (index, slot) in slots.enumerated() where slot.migrationIssue == nil {
            let layout = active.isEmpty && !slot.isBypassed && slot.component == .airwaveSpatial ? runtime.surroundLayout : nil
            let key = SlotKey(uid: uid, id: slot.id)
            if let prepared = sessions[key] {
                let failure = prepared.renderStatus
                if failure != noErr, prepared.effect?.reportedRenderFailure == false {
                    prepared.effect?.reportedRenderFailure = true
                    sessions[key]?.issue = "Render failed (\(failure)). Toggle bypass to retry."
                }
                guard !slot.isBypassed else { continue }
                if prepared.layout == layout {
                    if let live = prepared.effect, failure == noErr { active.append(live) }
                    continue
                }
                do {
                    if let state = try prepared.effect?.changedState(for: slot) {
                        profiles[uid]?.slots[index].state = state
                        persistProfiles()
                    }
                } catch {
                    sessions[key]?.issue = "Audio Unit settings could not be saved."
                    continue
                }
                discard(key)
            }
            guard components.contains(where: { $0.id == slot.component }) else { continue }
            load(effectSlot(slot.id, for: uid) ?? slot, for: uid, layout: layout, editing: false)
        }
        chain.replace(with: active)
    }

    func updateMixer(_ change: (AppMixer) -> Void) {
        change(mixer)
        let rows = mixer.rows
        if rows != mixerRows { mixerRows = rows }
        updatePlayback()
    }

    private func refreshOutputVolumes() {
        var levels: [String: Double] = [:]
        for device in connected { levels[device.uid] = OutputDeviceVolume.read(from: device)?.level }
        if levels != outputVolumes { outputVolumes = levels }
    }

    private func updatePlayback() {
        guard !suspendedForSleep, pendingCleanup.isEmpty else { return }
        guard let output else {
            setPlayback(.native)
            synchronizeEffects([])
            return
        }
        let previous = appPlaybackMute.processIDs
        let routing = mixer.routing(to: output, previouslyMuted: previous) { uid in
            guard rejectedOutputs[uid]?.shouldRetry != false, let device = connectedDevice(uid), device.canRouteApps else { return nil }
            return device
        }
        var plans = [routing.system] + routing.pinned.values.sorted { $0.output.uid < $1.output.uid }
        for i in plans.indices { plans[i].outputChannels = profiles[plans[i].output.uid]?.outputChannels }
        synchronizeEffects(plans)
        let primary = plans[0]
        guard isEnabled, systemChain.hasEffects || mixer.requiresRouting || primary.outputChannels != nil else {
            if captureCheck == .checking { return }
            setPlayback(.native)
            return
        }
        guard verificationStartup == nil else { return }
        if case .checking = playback { return }
        if case .failed = playback { return }
        guard captureVerified else { return startCheck(output, explicit: false) }
        appPlaybackMute.update(previous.union(routing.adjustedProcessIDs))
        defer {
            let renderedProcesses = Set(routes.values.flatMap(\.configuration.processIDs))
            appPlaybackMute.update(routing.adjustedProcessIDs.intersection(renderedProcesses))
        }
        for (uid, running) in routes where uid != output.uid {
            if let pin = routing.pinned[uid], Set(pin.processIDs).isSuperset(of: running.configuration.processIDs) { continue }
            retireRoute(uid)
        }
        guard pendingCleanup.isEmpty, primary != rejectedSystemRoute?.configuration else { return }
        for plan in plans {
            let uid = plan.output.uid
            do {
                try applyRoute(plan)
                guard pendingCleanup.isEmpty else { return }
                if rejectedSystemRoute != nil { rejectedSystemRoute = nil }
                if rejectedOutputs[uid] != nil { rejectedOutputs[uid] = nil }
            } catch {
                if uid != output.uid {
                    rejectPinnedRoute(plan.output)
                } else if routes[uid] != nil {
                    rejectedSystemRoute = (primary, "Mixer couldn’t update. \(error.localizedDescription)")
                } else { failPlayback(error.localizedDescription) }
                return
            }
        }
        playback = .processing
        if captureCheck != .verified { captureCheck = .verified }
    }

    private func applyRoute(_ configuration: PlaybackRouteConfiguration) throws {
        let uid = configuration.output.uid
        guard let chain = effectsByOutput[uid]?.chain else { return }
        if let previous = routes[uid] {
            if previous.configuration == configuration { return }
            do {
                if try previous.route.retarget(from: previous.configuration, to: configuration) {
                    routes[uid]?.configuration = configuration
                    return
                }
            } catch {
                retireRoute(uid)
                guard pendingCleanup.isEmpty else { return }
            }
        }
        let route = try SystemAudioRoute(configuration, render: chain.render)
        retireRoute(uid)
        guard pendingCleanup.isEmpty else { return }
        do {
            try route.start()
        } catch {
            stop(route)
            throw error
        }
        routes[uid] = LiveRoute(route: route, configuration: configuration,
                                lastCallbacks: chain.callbacks.load(ordering: .relaxed), lastCallbackTime: .now)
    }

    private func retireRoute(_ uid: String) {
        if let running = routes.removeValue(forKey: uid) { stop(running.route) }
    }
    private func stop(_ route: SystemAudioRoute) {
        if !route.stop() { pendingCleanup.append(route) }
    }
    private func rejectPinnedRoute(_ output: OutputDevice) {
        let uid = output.uid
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
                if running.configuration.includeRemainder { return restartInterruptedRoute() }
                return rejectPinnedRoute(running.configuration.output)
            }
            if callbacks != running.lastCallbacks {
                routes[uid]?.lastCallbacks = callbacks
                routes[uid]?.lastCallbackTime = Date()
            }
        }
    }

    private func startCheck(_ output: OutputDevice, explicit: Bool) {
        if verificationStartup?.isCancelled == false {
            captureCheck = .checking
            return
        }
        if verificationStartup == nil { setPlayback(.native) }
        guard verificationStartup == nil, pendingCleanup.isEmpty else {
            if explicit { captureCheck = .failed("Wait for the audio route to recover, then test again.") }
            return
        }
        if explicit { captureCheck = .checking }
        let config = PlaybackRouteConfiguration(output: output, outputChannels: profiles[output.uid]?.outputChannels)
        verificationStartup = Task.detached(priority: .userInitiated) { [weak self] in
            let signal = CaptureSignal()
            var route: SystemAudioRoute?
            do {
                try Task.checkCancellation()
                let created = try SystemAudioRoute(config, verification: true, render: signal.inspect)
                route = created
                try Task.checkCancellation()
                try created.start()
                guard await self?.acceptCheck(created, signal: signal) == true else { throw CancellationError() }
            } catch {
                let cleanup = route.flatMap { $0.stop() ? nil : $0 }
                await self?.finishStartup(error.localizedDescription, cleanup: cleanup)
            }
        }
    }

    // The worker relinquishes the route only if this check is still current.
    private func acceptCheck(_ route: SystemAudioRoute, signal: CaptureSignal) -> Bool {
        guard !Task.isCancelled else { return false }
        verificationStartup = nil
        let sound = captureCheck == .checking ? NSSound(contentsOfFile: "/System/Library/Sounds/Pop.aiff", byReference: true) : nil
        playback = .checking(route, signal, Date(), sound)
        sound?.volume = 0.18
        sound?.play()
        return true
    }

    private func finishStartup(_ reason: String, cleanup: SystemAudioRoute?) {
        verificationStartup = nil
        if let cleanup { pendingCleanup.append(cleanup) }
        if Task.isCancelled { updatePlayback() }
        else { failPlayback(reason) }
    }

    private func restartInterruptedRoute() {
        if recoveryAttempted { return failPlayback("System audio stopped reaching the host.") }
        recoveryAttempted = true
        captureVerified = false
        setPlayback(.native)
        updatePlayback()
    }

    private func failPlayback(_ reason: String) {
        captureCheck = .failed(reason)
        setPlayback(.failed)
    }

    private func setPlayback(_ next: Playback, keepAppPlaybackMuted: Bool = false) {
        verificationStartup?.cancel()
        if captureCheck == .checking { captureCheck = .idle }
        if case .checking(let route, _, _, let sound) = playback {
            stop(route)
            sound?.stop()
        }
        for running in routes.values { stop(running.route) }
        routes.removeAll()
        if !keepAppPlaybackMuted || !pendingCleanup.isEmpty { appPlaybackMute.update([]) }
        playback = next
        if rejectedSystemRoute != nil { rejectedSystemRoute = nil }
    }

    private func refreshDevices() {
        lastDeviceScan = Date()
        var seen: Set<String> = [], devices: [OutputDevice] = []
        for device in availableOutputs() where seen.insert(device.uid).inserted {
            if let output, device.uid == output.uid { devices.append(output) }
            else { devices.append(device) }
        }
        if let output, !seen.contains(output.uid) { devices.append(output) }
        if connected != devices {
            connected = devices
            rejectedOutputs = rejectedOutputs.filter { connectedDevice($0.key) == $0.value.output }
        }
        var updated = profiles
        for device in devices {
            updated[device.uid]?.name = device.name
            updated[device.uid]?.sampleRate = device.sampleRate
        }
        saveIfChanged(updated)
        repairEditingDevice()
    }

    private func repairEditingDevice() {
        if let uid = editingDeviceUID, connectedDevice(uid) != nil || profiles[uid] != nil || uid == output?.uid { return }
        editingDeviceUID = output?.uid ?? outputDevices.first?.id
    }

    private func newProfile(_ uid: String) -> DeviceProfile {
        let device = connectedDevice(uid)
        return DeviceProfile(name: device?.name ?? uid, sampleRate: device?.sampleRate, slots: [])
    }

    private func editProfile(_ uid: String, _ changes: (inout [EffectSlot]) -> Void) {
        changes(&profiles[uid, default: newProfile(uid)].slots)
        persistProfiles()
        updatePlayback()
    }

    private func discard(_ key: SlotKey) {
        sessions[key]?.window?.close()
        sessions.removeValue(forKey: key)?.task?.cancel()
    }

    private func discardSessions(for uid: String) {
        for key in sessions.keys where key.uid == uid { discard(key) }
    }

    private func stashEditorState(for selected: SlotKey? = nil) {
        var updated = profiles, recovered = false
        for (key, session) in sessions where session.window != nil && (selected == nil || key == selected) {
            guard let index = updated[key.uid]?.slots.firstIndex(where: { $0.id == key.id }),
                  var slot = updated[key.uid]?.slots[index] else { continue }
            do {
                guard let state = try session.effect?.changedState(for: slot) else { continue }
                if slot.migrationIssue != nil {
                    slot.migrationIssue = nil
                    slot.isBypassed = false
                    sessions[key]?.issue = nil
                    recovered = true
                }
                slot.state = state
                updated[key.uid]?.slots[index] = slot
            } catch { sessions[key]?.issue = "Audio Unit settings could not be saved." }
        }
        saveIfChanged(updated)
        if recovered { Task { [weak self] in self?.updatePlayback() } }
    }

    private func saveIfChanged(_ updated: [String: DeviceProfile]) {
        guard updated != profiles else { return }
        profiles = updated
        persistProfiles()
    }

    private func persistProfiles() {
        guard !storageReadOnly else { return }
        do {
            try store.save(profiles)
            storageError = nil
        } catch { storageError = "The effect chains could not be saved." }
    }
}

private final class CaptureSignal: Sendable {
    let received = Atomic<Bool>(false)
    func inspect(_ time: UnsafePointer<AudioTimeStamp>, _ planes: UnsafeBufferPointer<UnsafePointer<Float>?>?,
        _ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>,
        _ outputLeft: UnsafeMutablePointer<Float>, _ outputRight: UnsafeMutablePointer<Float>, _ frames: UInt32) {
        guard !received.load(ordering: .relaxed) else { return }
        for index in 0..<Int(frames) where abs(left[index]) > 0.0001 || abs(right[index]) > 0.0001 {
            received.store(true, ordering: .relaxed)
            return
        }
    }
}

private struct ParameterEditor: View {
    let unit: AUAudioUnit
    var body: some View {
        let parameters = unit.parameterTree?.allParameters ?? []
        if parameters.isEmpty {
            Text("This Audio Unit has no editable controls.").padding(24)
        } else {
            Form { ForEach(parameters, id: \.address) { ParameterControl(parameter: $0) } }
            .formStyle(.grouped).frame(minWidth: 350, minHeight: 230)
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
                    Slider(value: $value, in: parameter.minValue...parameter.maxValue) { Text(parameter.displayName) }
                    Text(formattedValue).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 52, alignment: .trailing)
                }
                .onChange(of: value) { _, newValue in parameter.value = newValue }
            }
        } else { LabeledContent(parameter.displayName, value: formattedValue) }
    }

    private var formattedValue: String {
        var displayed = value
        return parameter.string(fromValue: &displayed)
    }
}
