import Foundation

// Canonical Core Audio channel labels. Imported aliases are normalized by InputLayoutResolver.
nonisolated enum VirtualSpeaker: UInt32, Sendable {
    case FL = 1, FR = 2, FC = 3, LFE = 4, SL = 5, SR = 6, FLC = 7, FRC = 8
    case BC = 9, BL = 10, BR = 11, TFL = 13, TFR = 15, TBL = 16, TBR = 18
    case custom = 0xFFFF_FFFF
}

nonisolated struct InputLayout: Equatable, Sendable {
    let channels: [VirtualSpeaker]
    static let stereo = InputLayout(channels: [.FL, .FR])
    static let surround51 = InputLayout(channels: [.FL, .FR, .FC, .LFE, .BL, .BR])
    static let surround71 = InputLayout(channels: surround51.channels + [.SL, .SR])
    static let atmos714 = InputLayout(channels: surround71.channels + [.TFL, .TFR, .TBL, .TBR])
    static func detect(channelCount: Int) -> InputLayout {
        switch channelCount {
        case 2: .stereo
        case 4: InputLayout(channels: [.FL, .FR, .BL, .BR])
        case 6: .surround51
        case 8: .surround71
        case 12: .atmos714
        default: InputLayout(channels: Array(repeating: .custom, count: channelCount))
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
