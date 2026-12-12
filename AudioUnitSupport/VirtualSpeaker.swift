import Foundation

nonisolated enum VirtualSpeaker: Hashable, Sendable {
    case FL, FR, FC, LFE, BL, BR, SL, SR
    case TFL, TFR, TBL, TBR
    case FLC, FRC, BC
    case custom(String)
}

nonisolated struct InputLayout: Equatable, Sendable {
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

extension VirtualSpeaker {
    func hesuviChannels(count: Int) -> (Int, Int)? {
        let mirrored = count == 7
        switch self {
        case .FL: return (0, 1)
        case .FR: return mirrored ? (1, 0) : (8, 7)
        case .SL: return (2, 3)
        case .SR: return mirrored ? (3, 2) : (10, 9)
        case .BL: return (4, 5)
        case .BR: return mirrored ? (5, 4) : (12, 11)
        case .FC, .LFE: return (6, mirrored ? 6 : 13)
        default: return nil
        }
    }
}
