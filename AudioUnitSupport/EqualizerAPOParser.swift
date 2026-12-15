import Foundation

nonisolated struct EqualizerParseIssue: Equatable {
    let lineNumber: Int?, reason: String
}

nonisolated struct EqualizerParseError: LocalizedError, Equatable {
    let filename: String, issues: [EqualizerParseIssue]
    var issueDescription: String {
        issues.map { issue in
            issue.lineNumber.map { "line \($0): \(issue.reason)" } ?? issue.reason
        }.joined(separator: "; ")
    }
    var errorDescription: String? { "Could not read \(filename): \(issueDescription)" }
}

nonisolated struct EqualizerProblem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

nonisolated func requireEQ(_ valid: Bool, _ message: @autoclosure () -> String) throws {
    guard valid else { throw EqualizerProblem(message()) }
}

extension EqualizerAPOParser {
    static let maximumDataSize = 1_048_576, maximumFilterCount = 64
    static let maximumGraphicCurveCount = 4, maximumGraphicPointCount = 1_024
    static func parse(data: Data, filename: String, allowDeferred: Bool = true) throws -> EqualizerDefinition {
        try checkSize(data.count, filename: filename)
        guard let source = String(data: data, encoding: .utf8) else { throw failure(filename, "file is not valid UTF-8") }
        return try read(source, filename: filename).parse(allowDeferred: allowDeferred)
    }

    static func checkSize(_ bytes: Int, filename: String) throws {
        guard bytes <= maximumDataSize else { throw failure(filename, "file exceeds the 1 MiB limit") }
    }

    static func failure(_ filename: String, _ reason: String) -> EqualizerParseError {
        EqualizerParseError(filename: filename, issues: [.init(lineNumber: nil, reason: reason)])
    }

    struct Decoder {
        var filters = 0, iirOrder = 0, curves = 0, stereoCommands = 0
        var directives: [EqualizerDirective] = []
        mutating func append(_ command: Line) throws {
            let key = command.key, number = command.number
            if key == "preamp", let match = command.parameters?.wholeMatch(of: #/(?i)(\S+)\s+dB/#) {
                guard let gain = filterNumber(match.1) else { throw EqualizerProblem("Preamp must be a finite number") }
                directives.append(.preamp(gain))
            } else if key.hasPrefix("graphiceq") {
                curves += 1
                try requireEQ(curves <= maximumGraphicCurveCount,
                              "more than \(maximumGraphicCurveCount) GraphicEQ declarations are not allowed")
                guard key == "graphiceq", let argument = command.parameters else {
                    throw EqualizerProblem("malformed GraphicEQ directive")
                }
                directives.append(try .graphic(.init(sourceLine: number, points: parseGraphicPoints(argument))))
            } else if key.hasPrefix("filter") {
                filters += 1
                try requireEQ(filters <= maximumFilterCount, "more than 64 filter declarations are not allowed")
                guard key.wholeMatch(of: #/filter(?:\s+[0-9]+)?/#) != nil,
                      let match = command.parameters?.wholeMatch(of: #/(?i)(ON|OFF)(?:\s+(.*))?/#) else {
                    throw EqualizerProblem("malformed Filter directive")
                }
                guard match.1.lowercased() == "on" else { return }
                let argument = String(match.2 ?? "")
                if argument.lowercased() == "none" { return }
                if argument.prefix(while: { !$0.isWhitespace }).lowercased() == "iir" {
                    let filter = try EqualizerCustomIIR(argument)
                    iirOrder += filter.feedback.count
                    try requireEQ(iirOrder <= EqualizerCustomIIR.maximumCombinedOrder,
                                  "combined custom IIR order exceeds \(EqualizerCustomIIR.maximumCombinedOrder)")
                    directives.append(.iir(filter))
                } else {
                    directives.append(try .parametric(parseFilter(argument, lineNumber: number)))
                }
            } else if key == "convolution", command.parameters != nil {
                guard case .impulse(let asset) = command.attachment else {
                    throw EqualizerProblem("import the config folder with its WAV impulse responses")
                }
                directives.append(.convolution(asset))
            } else if let argument = command.parameters, let stereo = try EqualizerDirective.stereo(key, argument, line: number) {
                stereoCommands += 1
                try requireEQ(stereoCommands <= 64, "more than 64 stereo commands are not allowed")
                directives.append(stereo)
            } else {
                throw EqualizerProblem(key.hasPrefix("preamp") ? "malformed Preamp directive" : "unsupported directive")
            }
        }
    }

    private static let filterTypes: [String: EqualizerFilterType] = [
        "PK": .peaking, "PEQ": .peaking, "MODAL": .peaking,
        "LP": .lowPass, "LPQ": .lowPass, "HP": .highPass, "HPQ": .highPass,
        "BP": .bandPass, "NO": .notch, "AP": .allPass,
        "LS": .lowShelf, "LSC": .lowShelf, "HS": .highShelf, "HSC": .highShelf
    ]
    private static let filterPattern = try! NSRegularExpression(pattern: #"""
        ^(?<type>[a-z]+)(?:\s+(?<slope>\S+?)\s*dB)?
        \s+Fc\s*(?<frequency>(?:\S|\u00A0)+?)\s*H\s*z
        (?:\s+Gain\s*(?<gain>\S+?)\s*dB)?
        (?:\s+(?<unit>Q|BW\s+Oct)\s*(?<width>\S+))?
        (?:\s+T60\s+target\s+(?<target>\S+)\s*ms)?$
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])
    private static func parseFilter(_ argument: String, lineNumber: Int) throws -> EqualizerFilter {
        let source = argument as NSString, range = NSRange(location: 0, length: source.length)
        guard let match = filterPattern.firstMatch(in: argument, range: range), match.range == range else {
            throw EqualizerProblem("malformed Filter parameters")
        }
        func field(_ name: String) -> String {
            let group = match.range(withName: name)
            return group.location == NSNotFound ? "" : source.substring(with: group)
        }
        let name = field("type"), spelling = name.uppercased()
        guard let type = filterTypes[spelling] else { throw EqualizerProblem("unsupported filter type \(name)") }
        let frequency = field("frequency").replacingOccurrences(of: "\u{00A0}", with: "")
        guard let frequencyHz = filterNumber(frequency), frequencyHz > 0 else {
            throw EqualizerProblem("filter frequency must be finite and positive")
        }
        let isShelf = type == .lowShelf || type == .highShelf, requiresGain = isShelf || type == .peaking
        let gain = field("gain"), target = field("target"), slope = field("slope"), width = field("width")
        guard let gainDB = gain.isEmpty && !requiresGain ? 0 : filterNumber(gain) else {
            throw EqualizerProblem("filter requires a finite gain")
        }
        try requireEQ(target.isEmpty || (spelling == "MODAL" && filterNumber(target) != nil),
                      "malformed Filter parameters")
        let frequencyReference: EqualizerShelfFrequency = isShelf && !spelling.hasSuffix("C") ? .corner : .center
        let shape: EqualizerFilterShape
        if !slope.isEmpty {
            guard isShelf, width.isEmpty, let slope = filterNumber(slope), slope > 0 else {
                throw EqualizerProblem("shelf slope must be positive and used by itself on a shelf filter")
            }
            shape = .shelfSlope(normalized: slope / 12, frequency: frequencyReference)
        } else if field("unit").uppercased() == "Q" {
            guard let q = filterNumber(width), q > 0 else { throw EqualizerProblem("filter Q must be finite and positive") }
            shape = .q(q, frequency: frequencyReference)
        } else if !width.isEmpty {
            guard !isShelf, let bandwidth = filterNumber(width), bandwidth > 0 else {
                throw EqualizerProblem("filter octave bandwidth must be positive and used on a non-shelf filter")
            }
            shape = .bandwidthOctaves(bandwidth)
        } else {
            switch type {
            case .peaking, .allPass: throw EqualizerProblem("filter requires Q or octave bandwidth")
            case .lowShelf, .highShelf:
                // Equalizer APO uses a center frequency for a shelf with no explicit slope or Q.
                shape = .shelfSlope(normalized: 0.9, frequency: .center)
            case .lowPass, .highPass, .bandPass: shape = .q(sqrt(0.5))
            case .notch: shape = .q(30)
            }
        }
        return EqualizerFilter(sourceLine: lineNumber, type: type,
                               frequencyHz: frequencyHz, gainDB: gainDB, shape: shape)
    }
    private static func filterNumber(_ value: some StringProtocol) -> Double? { finiteDouble(value.replacingOccurrences(of: ",", with: ".")) }
    private static func parseGraphicPoints(_ argument: String) throws -> [EqualizerGraphicPoint] {
        let normalized = argument.contains(".") ? argument : argument.replacingOccurrences(of: ",", with: ".")
        let value = normalized.last == ";" ? normalized.dropLast() : normalized[...]
        let pairs = value.split(separator: ";", maxSplits: maximumGraphicPointCount, omittingEmptySubsequences: false)
        try requireEQ(pairs.count <= maximumGraphicPointCount,
                      "more than \(maximumGraphicPointCount) GraphicEQ points are not allowed")
        try requireEQ(!value.isEmpty, "GraphicEQ needs at least one frequency and gain pair")
        var frequencies = Set<Double>()
        return try pairs.map { pair -> EqualizerGraphicPoint in
            let fields = pair.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let frequencyHz = finiteDouble(fields[0]), frequencyHz >= 0,
                  let gainDB = finiteDouble(fields[1]) else {
                throw EqualizerProblem("GraphicEQ needs pairs of non-negative frequencies and finite gains")
            }
            guard frequencies.insert(frequencyHz).inserted else {
                throw EqualizerProblem("duplicate GraphicEQ frequency \(frequencyHz) Hz")
            }
            return .init(frequencyHz: frequencyHz, gainDB: gainDB)
        }.sorted { $0.frequencyHz < $1.frequencyHz }
    }

    private static func finiteDouble(_ value: some StringProtocol) -> Double? {
        guard let number = Double(value), number.isFinite else { return nil }
        return number
    }
}
