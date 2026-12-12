import Foundation

nonisolated enum EqualizerFilterType: Equatable {
    case peaking
    case lowPass
    case highPass
    case bandPass
    case notch
    case allPass
    case lowShelf
    case highShelf
}

nonisolated enum EqualizerShelfFrequency: Equatable {
    case center
    case corner
}

nonisolated enum EqualizerFilterShape: Equatable {
    case q(Double, frequency: EqualizerShelfFrequency = .center)
    case bandwidthOctaves(Double)
    case shelfSlope(normalized: Double, frequency: EqualizerShelfFrequency)
}

nonisolated struct EqualizerFilter: Equatable {
    let sourceLine: Int
    let isEnabled: Bool
    let type: EqualizerFilterType
    let frequencyHz: Double
    let gainDB: Double
    let shape: EqualizerFilterShape
}

nonisolated struct EqualizerGraphicPoint: Equatable {
    let frequencyHz: Double
    let gainDB: Double
}

nonisolated struct EqualizerGraphicCurve: Equatable {
    let sourceLine: Int
    let points: [EqualizerGraphicPoint]
}

nonisolated enum EqualizerDirective: Equatable {
    case preamp(Double)
    case parametric(EqualizerFilter)
    case graphic(EqualizerGraphicCurve)
    case stereo(EqualizerStereoCommand, line: Int)
    case convolution(EqualizerConvolutionAsset)
    case iir(EqualizerCustomIIR)
    case enterInclude
    case leaveInclude
}

nonisolated struct EqualizerDefinition: Equatable {
    let directives: [EqualizerDirective]
    let sourceLocations: [EqualizerConfigFiles.SourceLocation]
    let program: EqualizerConfigProgram?

    var preampDB: Double {
        var total: Double = 0
        for case let .preamp(gainDB) in directives {
            total += gainDB
        }
        return total
    }

    var filters: [EqualizerFilter] {
        directives.compactMap { directive in
            guard case let .parametric(filter) = directive else { return nil }
            return filter
        }
    }

    init(directives: [EqualizerDirective], sourceLocations: [EqualizerConfigFiles.SourceLocation] = [],
         program: EqualizerConfigProgram? = nil) {
        self.directives = directives
        self.sourceLocations = sourceLocations
        self.program = program
    }
}
