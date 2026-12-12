import Combine
import Foundation

nonisolated struct DeviceAudioProfile: Codable, Equatable, Identifiable, Sendable {
    var id: String { deviceUID }
    let deviceUID: String
    var deviceName: String
    var transport: String
    var hrirPresetID: UUID?
    var equalizerPresetID: UUID?
    var outputChannels: StereoOutputChannels? = nil
    var lastSeenAt: Date
}

nonisolated struct DeviceProfileEnvelope: Codable, Equatable, Sendable {
    let schemaVersion: Int
    var profiles: [DeviceAudioProfile]
}

nonisolated struct DeviceProfileTarget: Equatable, Identifiable, Sendable {
    var id: String { deviceUID }
    let deviceUID: String
    let deviceName: String
    let transport: String
    let isAvailable: Bool
    let isCurrent: Bool
    let savedProfile: DeviceAudioProfile?
}

nonisolated enum DeviceProfileEffect: Equatable, Sendable {
    case hrir
    case equalizer
    case routing
    case metadata
    case both
    /// Reset changed at least one effect and the saved output pair together.
    case reset
}

nonisolated struct DeviceProfileChange: Equatable, Sendable {
    let revision: UInt64
    let deviceUID: String
    let effect: DeviceProfileEffect
}

@MainActor
final class DeviceProfileManager: ObservableObject {
    static let shared = DeviceProfileManager()
    static let storageKey = "Airwave.DeviceProfiles.v1"
    static let legacyEqualizerSelectionKey = "Airwave.Equalizer.SelectedPresetID"

    @Published private(set) var profiles: [DeviceAudioProfile] = []
    @Published private(set) var availableOutputs: [OutputDeviceDescriptor] = []
    @Published private(set) var currentDeviceUID: String?
    @Published private(set) var editingDeviceUID: String?
    @Published private(set) var revision: UInt64 = 0
    let changes = PassthroughSubject<DeviceProfileChange, Never>()

    private let defaults: UserDefaults
    private let now: () -> Date
    private var inventoryOutputs: [OutputDeviceDescriptor] = []
    private var currentOutput: OutputDeviceDescriptor?

    var editingProfile: DeviceAudioProfile? { profile(for: editingDeviceUID) }
    var currentProfile: DeviceAudioProfile? { profile(for: currentDeviceUID) }
    var editingTarget: DeviceProfileTarget? { target(for: editingDeviceUID) }

    var sortedProfiles: [DeviceAudioProfile] {
        profiles.sorted { precedes($0.deviceUID, $0.deviceName, $1.deviceUID, $1.deviceName) }
    }

    var targets: [DeviceProfileTarget] {
        let saved = Dictionary(uniqueKeysWithValues: profiles.map { ($0.deviceUID, $0) })
        let connected = Set(availableOutputs.map(\.uid))
        let live = availableOutputs.map { output in
            DeviceProfileTarget(deviceUID: output.uid, deviceName: output.name, transport: output.transport,
                                isAvailable: true, isCurrent: output.uid == currentDeviceUID, savedProfile: saved[output.uid])
        }
        let offline = profiles.filter { !connected.contains($0.deviceUID) }.map { profile in
            DeviceProfileTarget(deviceUID: profile.deviceUID, deviceName: profile.deviceName, transport: profile.transport,
                                isAvailable: false, isCurrent: profile.deviceUID == currentDeviceUID, savedProfile: profile)
        }
        return (live + offline).sorted { precedes($0.deviceUID, $0.deviceName, $1.deviceUID, $1.deviceName) }
    }

    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        if let data = defaults.data(forKey: Self.storageKey) {
            do {
                let envelope = try JSONDecoder().decode(DeviceProfileEnvelope.self, from: data)
                guard envelope.schemaVersion == 1 else { throw CocoaError(.coderInvalidValue) }
                profiles = Self.deduplicated(envelope.profiles)
            } catch {
                Logger.log("[DeviceProfiles] Unable to decode v1 profile store; using empty state")
                profiles = []
            }
        } else {
            defaults.removeObject(forKey: Self.legacyEqualizerSelectionKey)
            persist()
        }
        profiles = sortedProfiles
    }

    func profile(for uid: String?) -> DeviceAudioProfile? {
        guard let uid else { return nil }
        return profiles.first { $0.deviceUID == uid }
    }

    func observeCurrentOutput(_ output: OutputDeviceDescriptor?) {
        guard let output, output.isConfigurationEligible else {
            currentDeviceUID = nil
            currentOutput = nil
            repairEditingTarget()
            rebuildAvailableOutputs()
            return
        }

        let current = currentOutput.map { output.retainingMissingRoutingMetadata(from: $0) } ?? output
        let activeDeviceChanged = currentDeviceUID != current.uid
        currentDeviceUID = current.uid
        currentOutput = current
        if activeDeviceChanged || target(for: editingDeviceUID) == nil {
            editingDeviceUID = current.uid
        }
        mergeCurrentOutputIntoInventory(current)
        refreshSavedMetadata(using: [current], updateLastSeen: true)
    }

    func updateAvailableOutputs(_ outputs: [OutputDeviceDescriptor]) {
        let previousByUID = Dictionary(uniqueKeysWithValues: inventoryOutputs.map { ($0.uid, $0) })
        let retained = outputs.map { output in
            previousByUID[output.uid].map { output.retainingMissingRoutingMetadata(from: $0) } ?? output
        }
        inventoryOutputs = Self.deduplicatedEligibleDescriptors(retained)
        rebuildAvailableOutputs()
        refreshSavedMetadata(using: inventoryOutputs)
        repairEditingTarget()
    }

    func selectEditingDevice(uid: String) {
        guard target(for: uid) != nil else { return }
        editingDeviceUID = uid
    }

    func setHRIRPresetID(_ id: UUID?) {
        guard let uid = editingDeviceUID else { return }
        setHRIRPresetID(id, for: uid)
    }

    func setEqualizerPresetID(_ id: UUID?) {
        guard let uid = editingDeviceUID else { return }
        setEqualizerPresetID(id, for: uid)
    }

    func setCurrentHRIRPresetID(_ id: UUID?) {
        guard let uid = currentDeviceUID else { return }
        setHRIRPresetID(id, for: uid)
    }

    func setHRIRPresetID(_ id: UUID?, for uid: String) {
        set(\.hrirPresetID, to: id, for: uid, effect: .hrir)
    }

    func setEqualizerPresetID(_ id: UUID?, for uid: String) {
        set(\.equalizerPresetID, to: id, for: uid, effect: .equalizer)
    }

    @discardableResult
    func setOutputChannels(_ channels: StereoOutputChannels?, for uid: String) -> Bool {
        if let channels {
            guard let output = availableOutputs.first(where: { $0.uid == uid }),
                  OutputRoutingResolver.isValidDestination(channels, output: output) else { return false }
        }
        return set(\.outputChannels, to: channels, for: uid, effect: .routing)
    }

    @discardableResult
    private func set<Value: Equatable>(_ field: WritableKeyPath<DeviceAudioProfile, Value?>,
                                       to value: Value?, for uid: String, effect: DeviceProfileEffect) -> Bool {
        if let index = index(of: uid) {
            guard profiles[index][keyPath: field] != value else { return false }
            profiles[index][keyPath: field] = value
        } else {
            guard let value, let output = availableOutputs.first(where: { $0.uid == uid }) else { return false }
            var profile = DeviceAudioProfile(deviceUID: uid, deviceName: output.name,
                                             transport: output.transport, lastSeenAt: now())
            profile[keyPath: field] = value
            profiles.append(profile)
        }
        mutate(uid: uid, effect: effect)
        return true
    }

    @discardableResult
    func resetProfile(deviceUID: String) -> Bool {
        guard let index = index(of: deviceUID) else { return false }

        let hadEffects = profiles[index].hrirPresetID != nil || profiles[index].equalizerPresetID != nil
        let hadOutputChannels = profiles[index].outputChannels != nil
        guard hadEffects || hadOutputChannels else { return false }

        profiles[index].hrirPresetID = nil
        profiles[index].equalizerPresetID = nil
        profiles[index].outputChannels = nil
        let change: DeviceProfileEffect = hadEffects && hadOutputChannels
            ? .reset
            : (hadEffects ? .both : .routing)
        mutate(uid: deviceUID, effect: change)
        return true
    }

    @discardableResult
    func forgetProfile(deviceUID: String) -> Bool {
        guard currentDeviceUID != deviceUID, let index = index(of: deviceUID) else { return false }

        profiles.remove(at: index)
        if editingDeviceUID == deviceUID, target(for: deviceUID) == nil {
            editingDeviceUID = currentDeviceUID ?? mostRecentlySeenProfileUID()
        }
        mutate(uid: deviceUID, effect: .metadata)
        return true
    }

    func clearMissingHRIRPresetIDs(_ ids: Set<UUID>) {
        batchClear(ids: ids, keyPath: \.hrirPresetID, effect: .hrir)
    }

    func clearMissingEqualizerPresetIDs(_ ids: Set<UUID>) {
        batchClear(ids: ids, keyPath: \.equalizerPresetID, effect: .equalizer)
    }

    private func target(for uid: String?) -> DeviceProfileTarget? {
        guard let uid else { return nil }
        return targets.first { $0.deviceUID == uid }
    }

    private func index(of uid: String) -> Int? {
        profiles.firstIndex { $0.deviceUID == uid }
    }

    private func mergeCurrentOutputIntoInventory(_ output: OutputDeviceDescriptor) {
        inventoryOutputs = Self.deduplicatedEligibleDescriptors(inventoryOutputs + [output])
        rebuildAvailableOutputs()
    }

    private func rebuildAvailableOutputs() {
        availableOutputs = Self.deduplicatedEligibleDescriptors(inventoryOutputs + (currentOutput.map { [$0] } ?? []))
    }

    private func refreshSavedMetadata(
        using outputs: [OutputDeviceDescriptor],
        updateLastSeen: Bool = false
    ) {
        var changed = false
        for output in outputs {
            guard let index = index(of: output.uid) else { continue }
            let materiallyChanged = profiles[index].deviceName != output.name || profiles[index].transport != output.transport
            guard materiallyChanged else { continue }
            profiles[index].deviceName = output.name
            profiles[index].transport = output.transport
            if updateLastSeen { profiles[index].lastSeenAt = now() }
            changed = true
        }
        guard changed else { return }
        profiles = sortedProfiles
    }

    private func repairEditingTarget() {
        guard let editingDeviceUID, target(for: editingDeviceUID) == nil else { return }
        self.editingDeviceUID = currentDeviceUID ?? mostRecentlySeenProfileUID()
    }

    private func mutate(uid: String, effect: DeviceProfileEffect) {
        profiles = sortedProfiles
        persist()
        emit(uid: uid, effect: effect)
    }

    private func batchClear(
        ids: Set<UUID>,
        keyPath: WritableKeyPath<DeviceAudioProfile, UUID?>,
        effect: DeviceProfileEffect
    ) {
        guard !ids.isEmpty else { return }
        var affected: [String] = []
        for index in profiles.indices where profiles[index][keyPath: keyPath].map(ids.contains) == true {
            profiles[index][keyPath: keyPath] = nil
            affected.append(profiles[index].deviceUID)
        }
        guard !affected.isEmpty else { return }
        persist()
        for uid in affected { emit(uid: uid, effect: effect) }
    }

    private func emit(uid: String, effect: DeviceProfileEffect) {
        revision &+= 1
        changes.send(.init(revision: revision, deviceUID: uid, effect: effect))
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(DeviceProfileEnvelope(schemaVersion: 1, profiles: profiles)) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private func mostRecentlySeenProfileUID() -> String? {
        profiles.max {
            if $0.lastSeenAt == $1.lastSeenAt { return $0.deviceUID < $1.deviceUID }
            return $0.lastSeenAt < $1.lastSeenAt
        }?.deviceUID
    }

    private func precedes(_ uid: String, _ name: String, _ otherUID: String, _ otherName: String) -> Bool {
        if uid == currentDeviceUID { return otherUID != currentDeviceUID }
        if otherUID == currentDeviceUID { return false }
        let order = name.localizedCaseInsensitiveCompare(otherName)
        return order == .orderedSame ? uid < otherUID : order == .orderedAscending
    }

    private static func deduplicated(_ profiles: [DeviceAudioProfile]) -> [DeviceAudioProfile] {
        Dictionary(grouping: profiles, by: \.deviceUID).compactMap { _, values in
            values.max(by: { $0.lastSeenAt < $1.lastSeenAt })
        }
    }

    private static func deduplicatedEligibleDescriptors(_ outputs: [OutputDeviceDescriptor]) -> [OutputDeviceDescriptor] {
        var result: [String: OutputDeviceDescriptor] = [:]
        for output in outputs where output.isConfigurationEligible {
            if let existing = result[output.uid] {
                let comparison = output.name.localizedCaseInsensitiveCompare(existing.name)
                if comparison == .orderedAscending || (comparison == .orderedSame && output.id.value < existing.id.value) {
                    result[output.uid] = output
                }
            } else {
                result[output.uid] = output
            }
        }
        return result.values.sorted { lhs, rhs in
            let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return comparison == .orderedSame ? lhs.uid < rhs.uid : comparison == .orderedAscending
        }
    }
}
