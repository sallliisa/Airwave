import Foundation

nonisolated enum EqualizerFilterType: Equatable {
    case peaking, lowPass, highPass, bandPass, notch, allPass, lowShelf, highShelf
}

nonisolated enum EqualizerShelfFrequency: Equatable { case center, corner }
nonisolated enum EqualizerFilterShape: Equatable {
    case q(Double, frequency: EqualizerShelfFrequency = .center)
    case bandwidthOctaves(Double)
    case shelfSlope(normalized: Double, frequency: EqualizerShelfFrequency)
}

nonisolated struct EqualizerFilter: Equatable {
    let sourceLine: Int
    let type: EqualizerFilterType
    let frequencyHz, gainDB: Double
    let shape: EqualizerFilterShape
}

nonisolated struct EqualizerGraphicPoint: Equatable {
    let frequencyHz, gainDB: Double
}

nonisolated struct EqualizerGraphicCurve: Equatable {
    let sourceLine: Int, points: [EqualizerGraphicPoint]
}

nonisolated struct EqualizerConvolutionAsset: Equatable {
    let sourceLine: Int, filename: String
    let sampleRate: Double, channels: [[Float]]
}

nonisolated enum EqualizerDirective: Equatable {
    case preamp(Double)
    case parametric(EqualizerFilter)
    case graphic(EqualizerGraphicCurve)
    case channel(EqualizerStereoChannels)
    case copy([EqualizerCopyAssignment])
    case delay(EqualizerDelay, line: Int)
    case convolution(EqualizerConvolutionAsset)
    case iir(EqualizerCustomIIR)
    case enterInclude, leaveInclude

    var isFilter: Bool {
        switch self {
        case .parametric, .graphic, .convolution, .iir: true
        default: false
        }
    }
    var isEffective: Bool {
        switch self {
        case .preamp(let gain): gain != 0
        case .copy, .delay: true
        default: isFilter
        }
    }
}

nonisolated struct EqualizerDefinition: Equatable {
    let directives: [EqualizerDirective]
    var sourceLocations: [EqualizerConfigFiles.SourceLocation] = []
    var program: EqualizerAPOParser?
    var preampDB: Double {
        var total: Double = 0
        for case let .preamp(gainDB) in directives { total += gainDB }
        return total
    }
}
