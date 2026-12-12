import AudioToolbox
import Foundation

struct ComponentID: Codable, Hashable {
    let type: OSType
    let subtype: OSType
    let manufacturer: OSType

    init(_ description: AudioComponentDescription) {
        type = description.componentType
        subtype = description.componentSubType
        manufacturer = description.componentManufacturer
    }

    static let airwaveSpatial = effect(subtype: 0x41777370, manufacturer: 0x41777665) // Awsp/Awve
    static let airwaveEqualizer = effect(subtype: 0x45714150, manufacturer: 0x536E6866) // EqAP/Snhf

    func manufacturerDisplayName(fallback: String) -> String {
        self == .airwaveEqualizer ? "Airwave" : fallback
    }

    private static func effect(subtype: OSType, manufacturer: OSType) -> Self {
        Self(AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: subtype, componentManufacturer: manufacturer,
            componentFlags: 0, componentFlagsMask: 0
        ))
    }

    var description: AudioComponentDescription {
        AudioComponentDescription(
            componentType: type,
            componentSubType: subtype,
            componentManufacturer: manufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }
}

struct EffectComponent: Identifiable, Equatable {
    let id: ComponentID
    let name: String
    let manufacturer: String
}

struct EffectSlot: Identifiable, Codable, Equatable {
    let id: UUID
    let component: ComponentID
    let name: String
    private(set) var manufacturer: String
    var isBypassed: Bool
    var state: Data?
    var migrationIssue: String?

    init(_ effect: EffectComponent) {
        id = UUID()
        component = effect.id
        name = effect.name
        manufacturer = effect.manufacturer
        isBypassed = false
    }

    mutating func upgrade() {
        manufacturer = component.manufacturerDisplayName(fallback: manufacturer)
        guard component == .airwaveSpatial, let data = state,
              var document = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              document["AirwaveSpatial.bypass"] as? Bool == true else { return }
        document["AirwaveSpatial.bypass"] = false
        guard let updated = try? PropertyListSerialization.data(fromPropertyList: document, format: .binary, options: 0)
        else { return }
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
    private let url: URL

    init(url: URL = URL.applicationSupportDirectory.appending(path: "Airwave/Effect Chains.plist")) {
        self.url = url
    }

    func load() throws -> [String: DeviceProfile] {
        guard let data = try PlistFile.read(url) else { return [:] }
        let decoder = PropertyListDecoder()
        if let profiles = try? decoder.decode([String: DeviceProfile].self, from: data) {
            return profiles
        }
        return try decoder.decode([String: [EffectSlot]].self, from: data).reduce(into: [:]) {
            $0[$1.key] = DeviceProfile(name: $1.key, slots: $1.value)
        }
    }

    func save(_ profiles: [String: DeviceProfile]) throws {
        try PlistFile.write(profiles, to: url)
    }
}

enum PlistFile {
    static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
