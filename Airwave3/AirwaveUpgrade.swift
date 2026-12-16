import AudioToolbox
import Foundation

struct LegacyAirwaveUpgrade {
    static let domain = "com.southneuhof.Airwave", profilesKey = "Airwave.DeviceProfiles.v1"
    static let completedKey = "Airwave.OnboardingV2.Completed", menuBarKey = "Airwave.Application.ShowInMenuBar"
    static let migrationKey = "Airwave.UpgradeTo3.Completed"
    private static let libraryMigrationKey = "Airwave.UpgradeTo3.PresetLibraryCompleted"
    private static let legacyKeys = [profilesKey, completedKey, menuBarKey]
    static func hasStagedPresets(defaults: UserDefaults) -> Bool { defaults.bool(forKey: libraryMigrationKey) }

    struct Source {
        let preferences: [String: Any], library: URL
        var exists: Bool {
            legacyKeys.contains { preferences[$0] != nil }
                || ["presets/presets.json", "Equalizer Presets/manifest.json"].contains {
                    FileManager.default.fileExists(atPath: library.appending(path: $0).path)
                }
        }
    }

    private struct Profiles: Decodable {
        struct Profile: Decodable {
            let deviceUID, deviceName: String
            let hrirPresetID, equalizerPresetID: UUID?
            let outputChannels: StereoOutputChannels?
        }
        let schemaVersion: Int, profiles: [Profile]
    }

    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { "Airwave 2 settings could not be imported. \(reason)" }
    }

    static func installedSource(defaults: UserDefaults) throws -> Source {
        let sandboxLibrary = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Containers/\(domain)/Data/Library", directoryHint: .isDirectory)
        let managedLibrary = sandboxLibrary.appending(path: "Application Support/Airwave", directoryHint: .isDirectory)
        let directPreferences = legacyKeys.reduce(into: [String: Any]()) { $0[$1] = defaults.object(forKey: $1) }
        let direct = Source(preferences: directPreferences, library: URL.applicationSupportDirectory.appending(path: "Airwave"))
        guard let bytes = try PlistFile.read(sandboxLibrary.appending(path: "Preferences/\(domain).plist")) else {
            let sandbox = Source(preferences: [:], library: managedLibrary)
            return directPreferences.isEmpty && sandbox.exists ? sandbox : direct
        }
        guard let preferences = try PlistFile.dictionary(bytes) else {
            throw Failure(reason: "The previous preferences are unreadable.")
        }
        let source = Source(preferences: preferences, library: managedLibrary)
        return source.exists ? source : direct
    }

    @MainActor @discardableResult
    static func migrate(defaults: UserDefaults, store: ProfileStore, presetLibrary: PresetMigrationStore,
                        source: () throws -> Source) throws -> Bool {
        let needsProfiles = !defaults.bool(forKey: migrationKey), needsLibrary = !hasStagedPresets(defaults: defaults)
        guard needsProfiles || needsLibrary else { return false }
        let old = try source()
        guard old.exists else { return false }
        let entries = PresetMigrationStore.legacyEntries(at: old.library)
        let libraryResult = Result {
            guard needsLibrary else { return }
            try presetLibrary.mergeLegacy(entries)
            defaults.set(true, forKey: libraryMigrationKey)
        }
        if needsProfiles {
            if let data = old.preferences[profilesKey] {
                guard let encoded = data as? Data else {
                    throw Failure(reason: "The previous device profiles have an unsupported format.")
                }
                let legacy = try JSONDecoder().decode(Profiles.self, from: encoded)
                guard legacy.schemaVersion == 1 else {
                    throw Failure(reason: "The previous device profiles have an unsupported version.")
                }
                var profiles = try store.load()
                let missing = legacy.profiles.filter { profiles[$0.deviceUID] == nil }
                for profile in missing {
                    let slots = [(EffectComponent.spatial, profile.hrirPresetID), (.equalizer, profile.equalizerPresetID)]
                        .compactMap { effect, id -> EffectSlot? in
                            guard let id else { return nil }
                            var slot = EffectSlot(effect)
                            slot.state = entries.first { $0.component == effect.id && $0.id == id }?.state
                            if slot.state == nil {
                                slot.isBypassed = true
                                slot.migrationIssue = "The Airwave 2 preset is unavailable. Choose a preset to restore this effect."
                            }
                            return slot
                        }
                    profiles[profile.deviceUID] = DeviceProfile(name: profile.deviceName, slots: slots, outputChannels: profile.outputChannels)
                }
                if !missing.isEmpty { try store.save(profiles) }
            }
            ShellModel.applyUpgradePreferences(to: defaults, completed: old.preferences[completedKey] as? Bool,
                                               showsMenuBar: old.preferences[menuBarKey] as? Bool)
            defaults.set(true, forKey: migrationKey)
        }
        try libraryResult.get()
        return true
    }
}

struct PresetMigrationStore {
    struct Entry: Codable, Equatable {
        let id: UUID, component: ComponentID
        let name: String, state: Data
        fileprivate var key: Key { Key(component: component, id: id) }
    }

    fileprivate struct Key: Codable, Hashable { let component: ComponentID, id: UUID }

    private struct DecodableEntry<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    private struct Document: Codable {
        var entries: [Entry] = [], deleted: Set<Key> = []
        init(at url: URL) throws {
            if let data = try PlistFile.read(url) { self = try PropertyListDecoder().decode(Self.self, from: data) }
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            entries = try values.decode([DecodableEntry<Entry>].self, forKey: .entries).compactMap(\.value)
            deleted = try values.decode(Set<Key>.self, forKey: .deleted)
        }
    }

    private struct LegacySpatial: Decodable { let id: UUID, name: String; let fileURL: URL }
    private struct LegacyEqualizer: Decodable { let id: UUID; let filename, displayName: String }
    private struct LegacyEqualizerManifest: Decodable { let presets: [DecodableEntry<LegacyEqualizer>] }

    var url = URL.applicationSupportDirectory.appending(path: "Airwave/Effect Presets.plist")
    func load(for component: ComponentID) throws -> [Entry] {
        try Document(at: url).entries.filter { $0.component == component }.sortedByName(\.name, tieBreak: \.id.uuidString)
    }

    func mergeLegacy(_ entries: [Entry]) throws {
        guard !entries.isEmpty else { return }
        var document = try Document(at: url)
        var known = document.deleted.union(document.entries.map(\.key))
        let additions = entries.filter { known.insert($0.key).inserted }
        guard !additions.isEmpty else { return }
        document.entries.append(contentsOf: additions)
        try PlistFile.write(document, to: url)
    }

    static func legacyEntries(at library: URL) -> [Entry] {
        func isDir(_ url: URL) -> Bool {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
        func read(_ filename: String, in folder: URL, limit: Int) -> Data? {
            guard !filename.isEmpty, filename != ".", filename != "..", !filename.contains("/"),
                  !filename.utf8.contains(0) else { return nil }
            let data = try? EqualizerConfigFiles.readFile(at: folder.appending(path: filename, directoryHint: .notDirectory), limit: limit)
            return data?.isEmpty == false ? data : nil
        }
        func manifest<T: Decodable>(_ name: String, in folder: URL) -> T? {
            guard isDir(folder), let bytes = read(name, in: folder, limit: 8 * 1_024 * 1_024) else { return nil }
            return try? JSONDecoder().decode(T.self, from: bytes)
        }
        guard isDir(library) else { return [] }
        let spatialDir = library.appending(path: "presets", directoryHint: .isDirectory)
        let eqDir = library.appending(path: "Equalizer Presets", directoryHint: .isDirectory)
        let spatial: [DecodableEntry<LegacySpatial>] = manifest("presets.json", in: spatialDir) ?? []
        let equalizer: LegacyEqualizerManifest? = manifest("manifest.json", in: eqDir)
        return spatial.compactMap { decoded in
            guard let preset = decoded.value,
                  let wav = read(preset.fileURL.lastPathComponent, in: spatialDir, limit: WAVLoader.maximumFileSize),
                  case let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let decodedWAV = try? WAVLoader.load(data: wav, checkHeader: true), decodedWAV.channelCount >= 2,
                  let state = try? PlistFile.encode([PresetDocument.spatialName: name, PresetDocument.impulseResponse: wav,
                                                     PresetDocument.spatialBypass: false]) else { return nil }
            return Entry(id: preset.id, component: .airwaveSpatial, name: name, state: state)
        } + (equalizer?.presets ?? []).compactMap { decoded in
            guard let preset = decoded.value,
                  let data = read(preset.filename, in: eqDir, limit: EqualizerConfigFiles.maximumArchiveSize),
                  case let name = preset.displayName.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            let selection = EqualizerAUState.Preset(name: name, filename: preset.filename, data: data)
            guard (try? EqualizerConfigFiles.parseManagedDefinition(data: data, filename: preset.filename)) != nil,
                  let state = try? PlistFile.encode(EqualizerAUState.document(preset: selection, context: nil)) else { return nil }
            return Entry(id: preset.id, component: .airwaveEqualizer, name: name, state: state)
        }
    }
}

@MainActor enum AudioUnitPresetUpgrade {
    static func migrate(from store: PresetMigrationStore, defaults: UserDefaults,
                        instantiate: EffectCatalog.Instantiate) async throws {
        let allCompletedKey = "Airwave.UpgradeTo3.AudioUnitPresetsCompleted"
        guard !defaults.bool(forKey: allCompletedKey) else { return }
        try await importAll([EffectComponent.spatial, .equalizer]) { effect in
            let effectKey = "Airwave.UpgradeTo3.AudioUnitPresets.\(effect.name)"
            guard !defaults.bool(forKey: effectKey) else { return }
            let importedKey = effectKey + ".ImportedIDs"
            var imported = Set(defaults.stringArray(forKey: importedKey) ?? [])
            let pending = try store.load(for: effect.id).filter { !imported.contains($0.id.uuidString) }
            if !pending.isEmpty {
                let unit = try await instantiate(effect.id)
                guard unit.supportsUserPresets else {
                    throw HostMessageError("The \(effect.name) Audio Unit isn't ready to import saved presets.")
                }
                try await importAll(pending) { entry in
                    try Task.checkCancellation()
                    try importPreset(entry, into: unit)
                    imported.insert(entry.id.uuidString)
                    defaults.set(imported.sorted(), forKey: importedKey)
                }
            }
            defaults.set(true, forKey: effectKey)
        }
        defaults.set(true, forKey: allCompletedKey)
    }

    private static func importAll<Item>(_ items: [Item], _ perform: @MainActor (Item) async throws -> Void) async throws {
        var firstError: Error?
        for item in items {
            do { try await perform(item) }
            catch {
                try Task.checkCancellation()
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    private static func importPreset(_ entry: PresetMigrationStore.Entry, into unit: AUAudioUnit) throws {
        let invalid = HostMessageError("The preset “\(entry.name)” could not be restored.")
        guard let state = try PlistFile.dictionary(entry.state) else { throw invalid }
        let existing = unit.userPresets
        var name = entry.name, suffix = 2
        while let conflict = existing.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            if let saved = try? unit.presetState(for: conflict),
               PresetDocument.matches(state, saved, for: entry.component) { return }
            name = "\(entry.name) (\(suffix))"
            suffix += 1
        }
        unit.fullStateForDocument = state
        guard let restored = unit.fullStateForDocument,
              PresetDocument.matches(state, restored, for: entry.component) else { throw invalid }
        let preset = AUAudioUnitPreset()
        preset.name = name
        preset.number = -1
        try unit.saveUserPreset(preset)
        guard PresetDocument.matches(state, try unit.presetState(for: preset), for: entry.component) else { throw invalid }
    }
}

enum PresetDocument {
    static let spatialName = "AirwaveSpatial.presetName", impulseResponse = "AirwaveSpatial.impulseResponse"
    static let spatialBypass = "AirwaveSpatial.bypass"
    private static let bundledSpatial = "AirwaveSpatial.bundledPreset"

    private enum Selection: Equatable {
        case spatial(bundled: String?, wav: Data?)
        case equalizer(filename: String, data: Data)
        init?(_ state: [String: Any], for component: ComponentID) {
            switch component {
            case .airwaveSpatial:
                let bundled = state[bundledSpatial] as? String, wav = state[impulseResponse] as? Data
                guard bundled != nil || (state[spatialName] is String && wav != nil) else { return nil }
                self = .spatial(bundled: bundled, wav: wav)
            case .airwaveEqualizer:
                guard let preset = try? EqualizerAUState(state).preset else { return nil }
                self = .equalizer(filename: preset.filename, data: preset.data)
            default: return nil
            }
        }
    }

    static func emptyState(for component: ComponentID) -> [String: Any] {
        component == .airwaveSpatial ? ["AirwaveSpatial.noPreset": true] : EqualizerAUState.document(preset: nil, context: nil)
    }
    static func hasSelection(_ state: [String: Any], for component: ComponentID) -> Bool {
        Selection(state, for: component) != nil
    }
    static func matches(_ expected: [String: Any], _ actual: [String: Any], for component: ComponentID) -> Bool {
        guard let lhs = Selection(expected, for: component), let rhs = Selection(actual, for: component) else { return false }
        return lhs == rhs
    }
}
