import Combine
import AVFoundation
import CoreAudioKit
import SwiftUI
import Synchronization

struct HostDeviceTarget: Identifiable, Equatable {
    let id, name: String
    let isCurrent: Bool
    let device: OutputDevice?, hasProfile: Bool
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

enum HostProcessingNotice {
    case warning(String)
    case captureFailure(String)
    var message: String {
        switch self {
        case .warning(let message), .captureFailure(let message): message
        }
    }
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
    @Published private var effectIssues: [String: [UUID: String]] = [:]
    private enum Playback {
        case native, startingCheck, processing, failed
        case checking(SystemAudioRoute, CaptureSignal, Date)
    }

    private let store: ProfileStore, defaults: UserDefaults
    private let presetLibrary: PresetMigrationStore?, migrationWarning: String?
    @Published private var presetUpgradeWarning: String?
    private var presetUpgrade: Task<Void, Never>?
    private let currentOutput: () throws -> OutputDevice
    private let availableOutputs: () -> [OutputDevice]
    private let systemChain = RenderChain()
    private let effectCatalog: EffectCatalog
    private let makeVerificationRoute: VerificationRouteFactory, mixer: AppMixer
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
    private var effectsByOutput: [String: OutputEffects] = [:]
    private var playback: Playback = .native
    private var verificationStartup: Task<Void, Never>?
    @Published private var pendingCleanup: [SystemAudioRoute] = []
    private var captureVerified = false, recoveryAttempted = false
    private var heartbeat: Timer?
    private typealias Editor = (deviceUID: String, effect: LiveEffect, spatialLayout: InputLayout?, window: NSWindow)
    private var editors: [UUID: Editor] = [:]
    private var openingEditors: [UUID: UUID] = [:]
    private var probeSound: NSSound?
    typealias VerificationRouteFactory = @Sendable (OutputDevice, StereoOutputChannels?, @escaping CapturedRender) throws -> SystemAudioRoute
    init(store: ProfileStore = ProfileStore(), defaults: UserDefaults = .standard,
        presetLibrary: PresetMigrationStore? = nil, migrationWarning: String? = nil,
        currentOutput: @escaping () throws -> OutputDevice = SystemAudioRoute.currentOutput,
        availableOutputs: @escaping () -> [OutputDevice] = SystemAudioRoute.availableOutputs,
        effectCatalog: EffectCatalog = EffectCatalog(),
        makeVerificationRoute: @escaping VerificationRouteFactory = { output, channels, render in
            try SystemAudioRoute(.init(output: output, outputChannels: channels), verification: true, render: render)
        }) {
        self.store = store
        self.defaults = defaults
        self.presetLibrary = presetLibrary
        self.migrationWarning = migrationWarning
        self.currentOutput = currentOutput
        self.availableOutputs = availableOutputs
        self.effectCatalog = effectCatalog
        self.makeVerificationRoute = makeVerificationRoute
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
        effectIssues.removeAll()
        for runtime in effectsByOutput.values { runtime.slots = runtime.slots.filter { !$0.value.failed } }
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
                                device: device, hasProfile: profile != nil, outputChannels: profile?.outputChannels)
    }
    private func connectedDevice(_ uid: String) -> OutputDevice? { connected.first { $0.uid == uid } }
    var editingSlots: [EffectSlot] { editingDeviceUID.flatMap { profiles[$0]?.slots } ?? [] }
    func effectSlot(_ id: UUID, for deviceUID: String) -> EffectSlot? { profiles[deviceUID]?.slots.first { $0.id == id } }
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
        closeEditor(id)
        setEffectIssue(nil, slot: id, deviceUID: uid)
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
        if !bypassed, let runtime = effectsByOutput[deviceUID], let slot = runtime.slots[id],
           slot.failed || slot.renderStatus != noErr {
            closeEditor(id)
            runtime.slots[id] = nil
        }
        editProfile(deviceUID) { $0[index].isBypassed = bypassed }
    }

    func resetEffects(for uid: String) {
        guard uid == output?.uid || connectedDevice(uid) != nil,
              let profile = profiles[uid], !profile.slots.isEmpty else { return }
        closeEditors(for: [uid])
        effectIssues[uid] = nil
        editProfile(uid) { $0.removeAll() }
    }

    func removeSavedProfile(for uid: String) {
        guard uid != output?.uid, connectedDevice(uid) == nil, profiles[uid] != nil else { return }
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
        if case .failed(let reason) = captureCheck { return .captureFailure(reason) }
        if let issue = storageError ?? migrationWarning ?? presetUpgradeWarning { return .warning(issue) }
        return rejectedSystemRoute.map { .warning($0.reason) }
    }

    func openEditingEditor(_ id: UUID) {
        guard let uid = editingDeviceUID, let slot = effectSlot(id, for: uid) else { return }
        if let editor = editors[id] { return editor.window.makeKeyAndOrderFront(nil) }
        guard openingEditors[id] == nil else { return }
        let runtime = effectsByOutput[uid], choosingReplacement = slot.migrationIssue != nil
        if let runtime, runtime.slots[id]?.unit == nil, !choosingReplacement { return }
        let token = UUID()
        openingEditors[id] = token
        let device = connectedDevice(uid), rate = device?.sampleRate ?? profiles[uid]?.sampleRate ?? 48_000
        let name = device?.name ?? profiles[uid]?.name ?? uid
        Task { [weak self] in
            guard let self else { return }
            defer { if self.openingEditors[id] == token { self.openingEditors[id] = nil } }
            if slot.component.isBuiltIn { await self.presetUpgrade?.value }
            guard self.openingEditors[id] == token else { return }
            do {
                let prepared = runtime?.slots[id]
                let layout = prepared?.unit == nil ? runtime?.surroundLayout : prepared?.layout
                let effect: LiveEffect
                if let live = prepared?.unit {
                    effect = live
                } else {
                    effect = try await LiveEffect.load(
                        slot, sampleRate: rate, maximumFrames: SystemAudioRoute.maximumFrames, spatialLayout: layout,
                        equalizerOutput: (uid: uid, name: name, channelCount: device?.capturedChannelCount),
                        instantiate: self.effectCatalog.instantiate)
                }
                let custom = await effect.unit.requestViewController()
                guard self.openingEditors[id] == token, self.effectSlot(id, for: uid) != nil,
                      self.effectsByOutput[uid] === runtime else { return }
                if let runtime, !choosingReplacement, runtime.slots[id]?.unit !== effect { return }
                let controller = custom ?? NSHostingController(rootView: ParameterEditor(unit: effect.unit))
                let window = self.makeEditorWindow(controller, slot: slot, deviceUID: uid)
                window.delegate = self
                window.center()
                self.editors[id] = Editor(deviceUID: uid, effect: effect, spatialLayout: layout, window: window)
                self.setEffectIssue(nil, slot: id, deviceUID: uid)
                window.makeKeyAndOrderFront(nil)
            } catch {
                if self.openingEditors[id] == token, self.effectSlot(id, for: uid) != nil {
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
        let window = NSWindow(hostTitle: slot.name, size: editorSize)
        window.styleMask.insert(.resizable)
        let container = NSViewController(), root = NSView()
        container.view = root
        container.addChild(editor)
        window.contentViewController = container
        let header = NSHostingView(rootView: HostEditorHeader(host: self, slot: slot, deviceUID: deviceUID))
        header.appearance = NSAppearance(named: .darkAqua)
        header.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(header)
        root.addSubview(content)
        let nativeTitlebarHeight = root.bounds.height - window.contentLayoutRect.height
        NSLayoutConstraint.activate([header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: HostEditorHeader.height),
            content.topAnchor.constraint(equalTo: header.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor), ])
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
        refreshHardware()
    }

    func shutdown() {
        suspendedForSleep = true
        presetUpgrade?.cancel()
        processObservation = nil
        outputObservation = nil
        stashEditorState(for: Array(editors.keys))
        heartbeat?.invalidate()
        heartbeat = nil
        setPlayback(.native)
        clearEffects()
        if !pendingCleanup.isEmpty { pendingCleanup.removeAll { $0.stop() } }
    }

    private func clearEffects() {
        for runtime in effectsByOutput.values { runtime.invalidate() }
        effectsByOutput.removeAll()
    }

    private func tick() {
        guard !suspendedForSleep else { return }
        if !pendingCleanup.isEmpty { pendingCleanup.removeAll { $0.stop() } }
        refreshHardware(scanDevices: Date().timeIntervalSince(lastDeviceScan) >= 2)
        stashEditorState(for: Array(editors.keys))
        for runtime in effectsByOutput.values { runtime.chain.reclaim() }
        switch playback {
        case .checking(let route, let signal, let started):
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
        case .native, .startingCheck, .failed: break
        }
    }

    private func refreshHardware(scanDevices: Bool = true) {
        guard !suspendedForSleep else { return }
        let next = try? currentOutput(), changed = next != output
        if changed {
            let followsOutput = editingDeviceUID == nil || editingDeviceUID == output?.uid
            closeEditors(for: Set([output?.uid, next?.uid].compactMap { $0 }))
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

    private func synchronizeEffects(system: OutputDevice, pinned: Set<String>) {
        var devices = Dictionary(uniqueKeysWithValues: connected.lazy
            .filter { pinned.contains($0.uid) }
            .map { ($0.uid, $0) })
        devices[system.uid] = system
        for (uid, old) in effectsByOutput where devices[uid] != old.output || old.isSystemOutput != (uid == system.uid) {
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
        let uid = runtime.output.uid, slots = profiles[uid]?.slots ?? []
        let runnable = slots.enumerated().lazy.filter { $0.element.migrationIssue == nil }
        let ids = Set(runnable.map { $0.element.id })
        for id in runtime.slots.keys where !ids.contains(id) { runtime.slots[id] = nil }
        var active: [LiveEffect] = []
        for (index, slot) in runnable {
            let layout = active.isEmpty && !slot.isBypassed && slot.component == .airwaveSpatial ? runtime.surroundLayout : nil
            if let prepared = runtime.slots[slot.id] {
                let failure = prepared.renderStatus
                if failure != noErr, prepared.unit?.reportedRenderFailure == false {
                    prepared.unit?.reportedRenderFailure = true
                    setEffectIssue("Render failed (\(failure)). Toggle bypass to retry.", slot: slot.id, deviceUID: uid)
                }
                guard !slot.isBypassed else { continue }
                if prepared.layout == layout {
                    if let live = prepared.unit, failure == noErr { active.append(live) }
                    continue
                }
                do {
                    if let state = try prepared.unit?.changedState(for: slot) {
                        profiles[uid]?.slots[index].state = state
                        persistProfiles()
                    }
                } catch {
                    setEffectIssue("Audio Unit settings could not be saved.", slot: slot.id, deviceUID: uid)
                    continue
                }
                closeEditor(slot.id)
            }
            prepareEffect(effectSlot(slot.id, for: uid) ?? slot, layout: layout, runtime: runtime)
        }
        runtime.chain.replace(with: active)
    }

    private func prepareEffect(_ slot: EffectSlot, layout: InputLayout?, runtime: OutputEffects) {
        let device = runtime.output, prepared = OutputEffects.Slot(layout: layout)
        runtime.slots[slot.id] = prepared
        guard components.contains(where: { $0.id == slot.component }) else {
            setEffectIssue("Audio Unit unavailable. Install it and rescan.", slot: slot.id, deviceUID: device.uid)
            return
        }
        setEffectIssue(nil, slot: slot.id, deviceUID: device.uid)
        let channels = runtime.isSystemOutput ? device.capturedChannelCount : 2
        prepared.task = Task { [weak self, weak prepared, instantiate = effectCatalog.instantiate] in
            do {
                let live = try await LiveEffect.load(
                    slot, sampleRate: device.sampleRate, maximumFrames: SystemAudioRoute.maximumFrames,
                    spatialLayout: layout, equalizerOutput: (device.uid, device.name, channels), instantiate: instantiate)
                prepared?.unit = live
            } catch {
                guard prepared != nil else { return }
                self?.setEffectIssue(error.localizedDescription, slot: slot.id, deviceUID: device.uid)
            }
            prepared?.task = nil
            self?.updatePlayback()
        }
    }

    private func setEffectIssue(_ issue: String?, slot: UUID, deviceUID: String) {
        guard effectIssues[deviceUID]?[slot] != issue else { return }
        effectIssues[deviceUID, default: [:]][slot] = issue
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
            clearEffects()
            return
        }
        let unavailable = rejectedOutputs.compactMap { $0.value.shouldRetry ? nil : $0.key }
        let available = Set(connected.lazy.filter(\.canRouteApps).map(\.uid)).subtracting(unavailable)
        let routing = mixer.routing(to: available, systemOutputUID: output.uid)
        synchronizeEffects(system: output, pinned: Set(routing.pinned.keys))
        guard let systemEffects = effectsByOutput[output.uid] else { return }
        let outputChannels = profiles[output.uid]?.outputChannels
        guard isEnabled, systemEffects.chain.hasEffects || mixer.requiresRouting || outputChannels != nil else {
            if captureCheck == .checking { return }
            setPlayback(.native)
            return
        }
        guard verificationStartup == nil else { return }
        if case .checking = playback { return }
        if case .failed = playback { return }
        guard captureVerified else { return startCheck(output, explicit: false) }
        let pinnedRoutes = routing.pinned, previouslyMuted = appPlaybackMute.processIDs
        let localProcesses = Set(routing.system.flatMap(\.processIDs))
        let exclusions = Set(pinnedRoutes.values.flatMap { $0.flatMap(\.processIDs) })
            .union(previouslyMuted.subtracting(localProcesses))
        let primary = PlaybackRouteConfiguration(output: output, sources: routing.system,
                                                 excludedProcessIDs: exclusions, outputChannels: outputChannels)
        appPlaybackMute.update(previouslyMuted.union(routing.adjustedProcessIDs))
        defer {
            let renderedProcesses = Set(routes.values.flatMap(\.configuration.processIDs))
            appPlaybackMute.update(routing.adjustedProcessIDs.intersection(renderedProcesses))
        }
        for (uid, running) in routes where uid != output.uid {
            if let sources = pinnedRoutes[uid],
               Set(sources.flatMap(\.processIDs)).isSuperset(of: running.configuration.processIDs) { continue }
            retireRoute(uid)
        }
        guard pendingCleanup.isEmpty, primary != rejectedSystemRoute?.configuration else { return }
        for uid in [output.uid] + pinnedRoutes.keys.sorted() {
            guard let runtime = effectsByOutput[uid] else { continue }
            let configuration = uid == output.uid ? primary : PlaybackRouteConfiguration(
                output: runtime.output, sources: pinnedRoutes[uid, default: []], includeRemainder: false,
                outputChannels: profiles[uid]?.outputChannels)
            do {
                try applyRoute(configuration, effects: runtime)
                guard pendingCleanup.isEmpty else { return }
                if rejectedSystemRoute != nil { rejectedSystemRoute = nil }
                if rejectedOutputs[uid] != nil { rejectedOutputs[uid] = nil }
            } catch {
                if uid != output.uid {
                    rejectPinnedRoute(runtime.output)
                } else if routes[uid] != nil {
                    rejectedSystemRoute = (primary, "Mixer couldn’t update. \(error.localizedDescription)")
                } else { failPlayback(error.localizedDescription) }
                return
            }
        }
        playback = .processing
        if captureCheck != .verified { captureCheck = .verified }
    }

    private func applyRoute(_ configuration: PlaybackRouteConfiguration, effects runtime: OutputEffects) throws {
        let uid = configuration.output.uid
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
        let route = try SystemAudioRoute(configuration, render: runtime.chain.render)
        retireRoute(uid)
        guard pendingCleanup.isEmpty else { return }
        do {
            try route.start()
        } catch {
            stop(route)
            throw error
        }
        routes[uid] = LiveRoute(route: route, configuration: configuration,
                                lastCallbacks: runtime.chain.callbacks.load(ordering: .relaxed), lastCallbackTime: .now)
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
        if case .startingCheck = playback {
            captureCheck = .checking
            return
        }
        if verificationStartup == nil { setPlayback(.native) }
        guard verificationStartup == nil, pendingCleanup.isEmpty else {
            if explicit { captureCheck = .failed("Wait for the audio route to recover, then test again.") }
            return
        }
        if explicit { captureCheck = .checking }
        playback = .startingCheck
        let signal = CaptureSignal(), channels = profiles[output.uid]?.outputChannels
        verificationStartup = Task.detached(priority: .userInitiated) { [weak self, makeVerificationRoute] in
            var route: SystemAudioRoute?
            do {
                try Task.checkCancellation()
                let created = try makeVerificationRoute(output, channels, signal.inspect)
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
        guard case .startingCheck = playback, !Task.isCancelled else { return false }
        verificationStartup = nil
        playback = .checking(route, signal, Date())
        if captureCheck == .checking {
            probeSound = NSSound(contentsOfFile: "/System/Library/Sounds/Pop.aiff", byReference: true)
            probeSound?.volume = 0.18
            probeSound?.play()
        }
        return true
    }

    private func finishStartup(_ reason: String, cleanup: SystemAudioRoute?) {
        verificationStartup = nil
        if let cleanup { pendingCleanup.append(cleanup) }
        if case .startingCheck = playback { failPlayback(reason) }
        else { updatePlayback() }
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
        if case .startingCheck = playback { verificationStartup?.cancel() }
        if captureCheck == .checking { captureCheck = .idle }
        if case .checking(let route, _, _) = playback { stop(route) }
        for running in routes.values { stop(running.route) }
        routes.removeAll()
        if !keepAppPlaybackMuted || !pendingCleanup.isEmpty { appPlaybackMute.update([]) }
        probeSound?.stop()
        probeSound = nil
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

    private func closeEditor(_ id: UUID) {
        openingEditors[id] = nil
        editors[id]?.window.close()
    }

    private func closeEditors(for devices: Set<String>) {
        for uid in devices { profiles[uid]?.slots.forEach { closeEditor($0.id) } }
    }
    private func stashEditorState(for ids: [UUID]) {
        var updated = profiles, recoveredActiveEffect = false
        for id in ids {
            guard let editor = editors[id], let slots = updated[editor.deviceUID]?.slots,
                  let index = slots.firstIndex(where: { $0.id == id }) else { continue }
            var slot = slots[index]
            do {
                guard let state = try editor.effect.changedState(for: slot) else { continue }
                if slot.migrationIssue != nil {
                    slot.migrationIssue = nil
                    slot.isBypassed = false
                    if let runtime = effectsByOutput[editor.deviceUID] {
                        runtime.slots[id] = OutputEffects.Slot(layout: editor.spatialLayout, unit: editor.effect)
                        setEffectIssue(nil, slot: id, deviceUID: editor.deviceUID)
                        recoveredActiveEffect = true
                    }
                }
                slot.state = state
                updated[editor.deviceUID]?.slots[index] = slot
            } catch { setEffectIssue("Audio Unit settings could not be saved.", slot: id, deviceUID: editor.deviceUID) }
        }
        saveIfChanged(updated)
        if recoveredActiveEffect { Task { [weak self] in self?.updatePlayback() } }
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
