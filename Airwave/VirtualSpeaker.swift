import Foundation

nonisolated enum VirtualSpeaker: Hashable, Codable, Sendable {
    case FL, FR, FC, LFE, BL, BR, SL, SR
    case TFL, TFR, TBL, TBR
    case FLC, FRC, BC
    case custom(String)

    var displayName: String {
        switch self {
        case .FL: "Front Left"
        case .FR: "Front Right"
        case .FC: "Front Center"
        case .LFE: "LFE"
        case .BL: "Back Left"
        case .BR: "Back Right"
        case .SL: "Side Left"
        case .SR: "Side Right"
        case .TFL: "Top Front Left"
        case .TFR: "Top Front Right"
        case .TBL: "Top Back Left"
        case .TBR: "Top Back Right"
        case .FLC: "Front Left Center"
        case .FRC: "Front Right Center"
        case .BC: "Back Center"
        case .custom(let name): name
        }
    }
}

nonisolated struct InputLayout: Equatable, Sendable, Codable {
    let channels: [VirtualSpeaker]
    let name: String

    static let stereo = InputLayout(channels: [.FL, .FR], name: "Stereo")
    static let surround51 = InputLayout(channels: [.FL, .FR, .FC, .LFE, .BL, .BR], name: "5.1 Surround")
    static let surround71 = InputLayout(channels: surround51.channels + [.SL, .SR], name: "7.1 Surround")
    static let atmos714 = InputLayout(channels: surround71.channels + [.TFL, .TFR, .TBL, .TBR], name: "7.1.4 Atmos")

    static func detect(channelCount: Int) -> InputLayout {
        switch channelCount {
        case 2: .stereo
        case 6: .surround51
        case 8: .surround71
        case 12: .atmos714
        default: InputLayout(channels: (0..<channelCount).map { .custom("Ch\($0)") }, name: "\(channelCount) Channel")
        }
    }
}

nonisolated struct HRIRChannelMap {
    private typealias Ears = (leftEar: Int, rightEar: Int)
    private let mapping: [VirtualSpeaker: Ears]

    func getIndices(for speaker: VirtualSpeaker) -> (leftEar: Int, rightEar: Int)? { mapping[speaker] }
    func hasMappingFor(_ speaker: VirtualSpeaker) -> Bool { mapping[speaker] != nil }

    // Seven-channel HeSuVi mirrors left-side responses. Fourteen-channel files store both ears.
    static func hesuvi7Channel(speakers: [VirtualSpeaker]) -> Self {
        let ears: [VirtualSpeaker: Ears] = [
            .FL: (0, 1), .FR: (1, 0), .SL: (2, 3), .SR: (3, 2),
            .BL: (4, 5), .BR: (5, 4), .FC: (6, 6), .LFE: (6, 6)
        ]
        return Self(mapping: ears.filter { speakers.contains($0.key) })
    }

    static func hesuvi14Channel(speakers: [VirtualSpeaker]) -> Self {
        let ears: [VirtualSpeaker: Ears] = [
            .FL: (0, 1), .FR: (8, 7), .SL: (2, 3), .SR: (10, 9),
            .BL: (4, 5), .BR: (12, 11), .FC: (6, 13), .LFE: (6, 13)
        ]
        return Self(mapping: ears.filter { speakers.contains($0.key) })
    }
}
