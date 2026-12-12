import Foundation

nonisolated struct EqualizerAUState {
    struct Preset {
        let name: String
        let filename: String
        let data: Data
        var factoryPresetNumber: Int?
        var userPresetNumber: Int?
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

        func named(_ name: String) -> Preset {
            if let legacyText { return Preset(name: name, legacyText: legacyText) }
            return Preset(name: name, filename: filename, data: data)
        }
    }

    struct OutputContext: Equatable, Sendable {
        let deviceName: String
        let deviceUID: String
        let inputChannelCount: Int

        fileprivate var dictionary: [String: Any] {
            ["deviceName": deviceName, "deviceUID": deviceUID, "inputChannelCount": inputChannelCount]
        }
    }

    let preset: Preset?
    let context: OutputContext?
    let bypass: Bool

    private enum Key {
        static let version = "Equalizer.version"
        static let name = "Equalizer.presetName"
        static let text = "Equalizer.presetText"
        static let filename = "Equalizer.presetFilename"
        static let data = "Equalizer.presetData"
        static let factoryPresetNumber = "Equalizer.factoryPresetNumber"
        static let userPresetNumber = "Equalizer.userPresetNumber"
        static let context = "Equalizer.outputContext"
        static let bypass = "Equalizer.bypass"
    }

    init(_ dictionary: [String: Any]?) throws {
        let state = dictionary ?? [:]
        if let context = state[Key.context] {
            guard let fields = context as? [String: Any],
                  let deviceName = fields["deviceName"] as? String,
                  let deviceUID = fields["deviceUID"] as? String,
                  let inputChannelCount = fields["inputChannelCount"] as? Int,
                  inputChannelCount > 0 else { throw InvalidDocument() }
            self.context = OutputContext(deviceName: deviceName, deviceUID: deviceUID, inputChannelCount: inputChannelCount)
        } else {
            context = nil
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
        default:
            throw InvalidDocument()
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
