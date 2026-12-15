import AudioToolbox
import Foundation

struct ComponentID: Codable, Hashable {
    let type, subtype, manufacturer: OSType
    static let airwaveSpatial = ComponentID(type: kAudioUnitType_Effect, subtype: 0x41777370, manufacturer: 0x41777665)
    static let airwaveEqualizer = ComponentID(type: kAudioUnitType_Effect, subtype: 0x45714150, manufacturer: 0x536E6866)
    var isBuiltIn: Bool { self == .airwaveSpatial || self == .airwaveEqualizer }
    func manufacturerDisplayName(fallback: String) -> String { self == .airwaveEqualizer ? "Airwave" : fallback }
    var description: AudioComponentDescription {
        .init(componentType: type, componentSubType: subtype, componentManufacturer: manufacturer,
              componentFlags: 0, componentFlagsMask: 0)
    }
}

extension ComponentID {
    init(_ description: AudioComponentDescription) {
        self.init(type: description.componentType, subtype: description.componentSubType, manufacturer: description.componentManufacturer)
    }
}

struct EffectComponent: Identifiable, Equatable {
    let id: ComponentID
    let name, manufacturer: String
    static let spatial = Self(id: .airwaveSpatial, name: "Spatial", manufacturer: "Airwave")
    static let equalizer = Self(id: .airwaveEqualizer, name: "Equalizer", manufacturer: "Airwave")
}

struct EffectSlot: Identifiable, Codable, Equatable {
    let id: UUID, component: ComponentID
    let name: String
    private(set) var manufacturer: String
    var isBypassed = false
    var state: Data?
    var migrationIssue: String?
    init(_ effect: EffectComponent) {
        id = UUID()
        component = effect.id
        name = effect.name
        manufacturer = effect.manufacturer
    }

    mutating func upgrade() {
        manufacturer = component.manufacturerDisplayName(fallback: manufacturer)
        guard component == .airwaveSpatial, let data = state,
              var document = try? PlistFile.dictionary(data),
              document["AirwaveSpatial.bypass"] as? Bool == true else { return }
        document["AirwaveSpatial.bypass"] = false
        guard let updated = try? PlistFile.encode(document) else { return }
        isBypassed = true
        state = updated
    }
}

struct DeviceProfile: Codable, Equatable {
    var name: String
    var sampleRate: Double?
    var slots: [EffectSlot]
    var outputChannels: StereoOutputChannels? = nil
}

struct ProfileStore {
    private(set) var url = URL.applicationSupportDirectory.appending(path: "Airwave/Effect Chains.plist")
    func load() throws -> [String: DeviceProfile] {
        guard let data = try PlistFile.read(url) else { return [:] }
        let decoder = PropertyListDecoder()
        if let profiles = try? decoder.decode([String: DeviceProfile].self, from: data) { return profiles }
        return try decoder.decode([String: [EffectSlot]].self, from: data).reduce(into: [:]) {
            $0[$1.key] = DeviceProfile(name: $1.key, slots: $1.value)
        }
    }
    func save(_ profiles: [String: DeviceProfile]) throws { try PlistFile.write(profiles, to: url) }
}

enum PlistFile {
    static func dictionary(_ data: Data) throws -> [String: Any]? {
        try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    static func encode(_ state: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)
    }

    static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        let data = try PropertyListEncoder().encode(value)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
