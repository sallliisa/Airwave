import AudioToolbox
import Foundation

@MainActor enum AudioUnitPresetUpgrade {
    static func migrate(from store: PresetMigrationStore, defaults: UserDefaults,
                        instantiate: EffectCatalog.Instantiate) async throws {
        let allCompletedKey = "Airwave.UpgradeTo3.AudioUnitPresetsCompleted"
        guard !defaults.bool(forKey: allCompletedKey) else { return }
        let effects = [(ComponentID.airwaveSpatial, "Spatial"), (.airwaveEqualizer, "Equalizer")]
        try await importAll(effects) { component, effectName in
            let effectKey = "Airwave.UpgradeTo3.AudioUnitPresets.\(effectName)"
            guard !defaults.bool(forKey: effectKey) else { return }
            let entries = try store.load(for: component)
            let importedKey = effectKey + ".ImportedIDs"
            var imported = Set(defaults.stringArray(forKey: importedKey) ?? [])
            let pending = entries.filter { !imported.contains($0.id.uuidString) }
            if !pending.isEmpty {
                let unit = try await instantiate(component)
                guard unit.supportsUserPresets else {
                    throw PresetImportError(errorDescription: "The \(effectName) Audio Unit isn't ready to import saved presets.")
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

    private struct PresetImportError: LocalizedError {
        let errorDescription: String?
    }

    private static func importPreset(_ entry: PresetMigrationStore.Entry, into unit: AUAudioUnit) throws {
        let invalid = PresetImportError(errorDescription: "The preset “\(entry.name)” could not be restored.")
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
    private static let bundledSpatial = "AirwaveSpatial.bundledPreset"
    private static let spatialName = "AirwaveSpatial.presetName"
    private static let impulseResponse = "AirwaveSpatial.impulseResponse"
    static func emptyState(for component: ComponentID) -> [String: Any] {
        if component == .airwaveSpatial { return ["AirwaveSpatial.noPreset": true] }
        return EqualizerAUState.document(preset: nil, context: nil)
    }

    static func hasSelection(_ state: [String: Any], for component: ComponentID) -> Bool {
        switch component {
        case .airwaveSpatial: return state[bundledSpatial] is String || (state[spatialName] is String && state[impulseResponse] is Data)
        case .airwaveEqualizer: return (try? EqualizerAUState(state).preset) != nil
        default: return false
        }
    }

    static func matches(_ expected: [String: Any], _ actual: [String: Any], for component: ComponentID) -> Bool {
        switch component {
        case .airwaveSpatial: return hasSelection(expected, for: component)
                && expected[bundledSpatial] as? String == actual[bundledSpatial] as? String
                && expected[impulseResponse] as? Data == actual[impulseResponse] as? Data
        case .airwaveEqualizer:
            guard let old = try? EqualizerAUState(expected).preset, let new = try? EqualizerAUState(actual).preset else { return false }
            return old.filename == new.filename && old.data == new.data
        default: return false
        }
    }
}
