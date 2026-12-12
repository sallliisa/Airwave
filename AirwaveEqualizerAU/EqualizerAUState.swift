import Foundation

nonisolated struct EqualizerAUState {
    struct Preset {
        let name, filename: String
        let data: Data
        var factoryPresetNumber, userPresetNumber: Int?
        fileprivate let isLegacyText: Bool
        init(name: String, filename: String, data: Data, factoryPresetNumber: Int? = nil) {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            self.name = name.isEmpty ? "Preset" : name
            self.filename = filename
            self.data = data
            self.factoryPresetNumber = factoryPresetNumber
            self.isLegacyText = false
        }
        init(name: String, legacyText: String) {
            self.name = name
            self.filename = "Preset.txt"
            self.data = Data(legacyText.utf8)
            self.isLegacyText = true
        }
        var legacyText: String? { isLegacyText ? String(decoding: data, as: UTF8.self) : nil }
        func named(_ name: String, number: Int? = nil) -> Preset {
            var copy = legacyText.map { Preset(name: name, legacyText: $0) } ?? Preset(name: name, filename: filename, data: data)
            copy.userPresetNumber = number
            return copy
        }
    }

    struct OutputContext: Equatable, Sendable {
        let deviceName, deviceUID: String
        let inputChannelCount: Int
        fileprivate var dictionary: [String: Any] {
            ["deviceName": deviceName, "deviceUID": deviceUID, "inputChannelCount": inputChannelCount]
        }
    }

    let preset: Preset?, context: OutputContext?
    let bypass: Bool
    private enum Key {
        static let version = "Equalizer.version", name = "Equalizer.presetName"
        static let text = "Equalizer.presetText", filename = "Equalizer.presetFilename"
        static let data = "Equalizer.presetData", factoryPresetNumber = "Equalizer.factoryPresetNumber"
        static let userPresetNumber = "Equalizer.userPresetNumber", context = "Equalizer.outputContext"
        static let bypass = "Equalizer.bypass"
    }

    init(_ dictionary: [String: Any]?) throws {
        let state = dictionary ?? [:]
        context = try state[Key.context].map { value in
            guard let fields = value as? [String: Any],
                  let deviceName = fields["deviceName"] as? String, let deviceUID = fields["deviceUID"] as? String,
                  let count = fields["inputChannelCount"] as? Int, count > 0 else { throw InvalidDocument() }
            return OutputContext(deviceName: deviceName, deviceUID: deviceUID, inputChannelCount: count)
        }
        guard let bypass = (state[Key.bypass] ?? false) as? Bool else { throw InvalidDocument() }
        self.bypass = bypass
        let version = state[Key.version] as? Int
        let hasPreset = [Key.name, Key.text, Key.filename, Key.data, Key.factoryPresetNumber, Key.userPresetNumber]
            .contains { state[$0] != nil }
        if !hasPreset {
            guard version == 1 || version == 2 || (state[Key.version] == nil && state[Key.bypass] == nil) else {
                throw InvalidDocument()
            }
            preset = nil
            return
        }
        guard let name = state[Key.name] as? String else { throw InvalidDocument() }
        var selection: Preset
        switch version {
        case 1:
            guard let text = state[Key.text] as? String else { throw InvalidDocument() }
            selection = Preset(name: name, legacyText: text)
        case 2:
            guard let filename = state[Key.filename] as? String,
                  let bytes = state[Key.data] as? Data else { throw InvalidDocument() }
            selection = Preset(name: name, filename: filename, data: bytes,
                               factoryPresetNumber: state[Key.factoryPresetNumber] as? Int)
        default: throw InvalidDocument()
        }
        if let number = state[Key.userPresetNumber] as? Int, number < 0 { selection.userPresetNumber = number }
        preset = selection
    }

    static func document(preset: Preset?, context: OutputContext?, bypass: Bool = false,
                         including base: [String: Any] = [:]) -> [String: Any] {
        var state = base
        let legacy = preset?.legacyText
        state[Key.version] = legacy == nil ? 2 : 1
        state[Key.bypass] = bypass
        state[Key.context] = context?.dictionary
        state[Key.name] = preset?.name
        state[Key.text] = legacy
        state[Key.filename] = legacy == nil ? preset?.filename : nil
        state[Key.data] = legacy == nil ? preset?.data : nil
        state[Key.factoryPresetNumber] = preset?.factoryPresetNumber
        state[Key.userPresetNumber] = preset?.userPresetNumber
        return state
    }

    static func settingOutputContext(_ context: OutputContext, in state: [String: Any]?) -> [String: Any] {
        var result = state ?? [:]
        result[Key.context] = context.dictionary
        return result
    }

    private struct InvalidDocument: LocalizedError {
        var errorDescription: String? { "The saved Equalizer preset has an invalid or unsupported format." }
    }
}
