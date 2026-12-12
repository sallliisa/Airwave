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

nonisolated enum EqualizerAPOParser {
    static let maximumDataSize = 1_048_576, maximumFilterCount = 64
    static let maximumGraphicCurveCount = 4, maximumGraphicPointCount = 1_024
    private static let filterPattern = try! NSRegularExpression(
        pattern: #"^([a-z]+)(?:\s+(\S+?)\s*dB)?\s+Fc\s*((?:\S|\u00A0)+?)\s*H\s*z(?:\s+Gain\s*(\S+?)\s*dB)?(?:\s+(?:(Q)|(BW\s+Oct))\s*(\S+))?(?:\s+T60\s+target\s+(\S+)\s*ms)?$"#,
        options: .caseInsensitive)
    static func parse(data: Data, filename: String, allowDeferred: Bool = true) throws -> EqualizerDefinition {
        guard data.count <= maximumDataSize else { throw failure(filename, "file exceeds the 1 MiB limit") }
        guard var source = String(data: data, encoding: .utf8) else { throw failure(filename, "file is not valid UTF-8") }
        if source.first == "\u{FEFF}" { source.removeFirst() }
        let raw = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let lines = raw.enumerated().compactMap { index, text -> EqualizerConfigProgram.Line? in
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return line.isEmpty || line.hasPrefix("#") ? nil : .command(index + 1, line)
        }
        return try parse(lines: lines, filename: filename, allowDeferred: allowDeferred, lineCount: raw.count)
    }

    private static func failure(_ filename: String, _ reason: String) -> EqualizerParseError {
        EqualizerParseError(filename: filename, issues: [.init(lineNumber: nil, reason: reason)])
    }

    static func parse(lines: [EqualizerConfigProgram.Line], filename: String, assets: [Int: EqualizerConvolutionAsset] = [:],
                      allowDeferred: Bool = true, lineCount: Int) throws -> EqualizerDefinition {
        if allowDeferred && lines.contains(where: EqualizerConfigProgram.needsEvaluation) {
            let program = EqualizerConfigProgram(lines: lines, filename: filename, assets: assets,
                                                  lineCount: lineCount)
            try program.validate()
            return EqualizerDefinition(directives: [], program: program)
        }
        var filters = 0, iirOrder = 0, curves = 0, stereoCommands = 0
        var directives: [EqualizerDirective] = [], issues: [EqualizerParseIssue] = []
        func parseLine(_ line: String, at number: Int) throws -> EqualizerDirective? {
            if let match = line.wholeMatch(of: #/(?i)Preamp\s*:\s*(\S+)\s+dB/#) {
                guard let gain = filterNumber(String(match.1)) else { throw EqualizerProblem("Preamp must be a finite number") }
                return .preamp(gain)
            }
            let key = line.lowercased()
            if key.hasPrefix("graphiceq") {
                curves += 1
                try requireEQ(curves <= maximumGraphicCurveCount,
                              "more than \(maximumGraphicCurveCount) GraphicEQ declarations are not allowed")
                guard let match = line.wholeMatch(of: #/(?i)GraphicEQ\s*:\s*(.*)/#) else {
                    throw EqualizerProblem("malformed GraphicEQ directive")
                }
                return try .graphic(.init(sourceLine: number, points: parseGraphicPoints(String(match.1))))
            }
            if key.hasPrefix("filter") {
                filters += 1
                try requireEQ(filters <= maximumFilterCount, "more than 64 filter declarations are not allowed")
                guard let match = line.wholeMatch(of: #/(?i)Filter(?:\s+[0-9]+)?\s*:\s*(ON|OFF)(?:\s+(.*))?/#) else {
                    throw EqualizerProblem("malformed Filter directive")
                }
                let enabled = match.1.lowercased() == "on", argument = String(match.2 ?? "")
                if argument.lowercased() == "none" { return nil }
                if argument.prefix(while: { !$0.isWhitespace }).lowercased() == "iir" {
                    guard enabled else { return nil }
                    let filter = try EqualizerCustomIIR(argument, sourceLine: number)
                    iirOrder += filter.feedback.count
                    try requireEQ(iirOrder <= EqualizerCustomIIR.maximumCombinedOrder,
                                  "combined custom IIR order exceeds \(EqualizerCustomIIR.maximumCombinedOrder)")
                    return .iir(filter)
                }
                do {
                    return try .parametric(parseFilter(argument, lineNumber: number, isEnabled: enabled))
                } catch where !enabled { return nil }
            }
            if let command = EqualizerConfigProgram.CommandLine(line) {
                if command.key == "convolution" {
                    guard let asset = assets[number] else {
                        throw EqualizerProblem("import the config folder with its WAV impulse responses")
                    }
                    return .convolution(asset)
                }
                if let stereo = try EqualizerStereoCommand.parse(command: command.key, parameters: command.parameters) {
                    stereoCommands += 1
                    try requireEQ(stereoCommands <= 64, "more than 64 stereo commands are not allowed")
                    return .stereo(stereo, line: number)
                }
            }
            throw EqualizerProblem(key.hasPrefix("preamp") ? "malformed Preamp directive" : "unsupported directive")
        }
        // Preserve the byte limit even when expansion blanks out inactive lines.
        var bytes = max(0, lineCount - 1)
        for item in lines {
            switch item {
            case .scope(_, let entering): directives.append(entering ? .enterInclude : .leaveInclude)
            case .command(let number, let text):
                bytes += text.utf8.count
                guard bytes <= maximumDataSize else { throw failure(filename, "file exceeds the 1 MiB limit") }
                let line = allowDeferred ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    if let directive = try parseLine(line, at: number) { directives.append(directive) }
                } catch { issues.append(.init(lineNumber: number, reason: error.localizedDescription)) }
            }
        }
        if allowDeferred && issues.isEmpty && !directives.contains(where: \.isEffective) {
            issues.append(.init(lineNumber: nil,
                reason: "effective configuration must contain a non-zero preamp, an enabled filter, a GraphicEQ curve, Copy, or Delay"
            ))
        }
        guard issues.isEmpty else { throw EqualizerParseError(filename: filename, issues: issues) }
        return EqualizerDefinition(directives: directives)
    }

    private static let filterTypes: [String: EqualizerFilterType] = [
        "PK": .peaking, "PEQ": .peaking, "MODAL": .peaking,
        "LP": .lowPass, "LPQ": .lowPass, "HP": .highPass, "HPQ": .highPass,
        "BP": .bandPass, "NO": .notch, "AP": .allPass,
        "LS": .lowShelf, "LSC": .lowShelf, "HS": .highShelf, "HSC": .highShelf
    ]
    private static func parseFilter(_ argument: String, lineNumber: Int, isEnabled: Bool) throws -> EqualizerFilter {
        let source = argument as NSString, range = NSRange(location: 0, length: source.length)
        guard let match = filterPattern.firstMatch(in: argument, range: range), match.range == range else {
            throw EqualizerProblem("malformed Filter parameters")
        }
        let fields = (1..<match.numberOfRanges).map { index in
            let group = match.range(at: index)
            return group.location == NSNotFound ? "" : source.substring(with: group)
        }
        let spelling = fields[0].uppercased()
        guard let type = filterTypes[spelling] else { throw EqualizerProblem("unsupported filter type \(fields[0])") }
        let frequency = fields[2].replacingOccurrences(of: "\u{00A0}", with: "")
        guard let frequencyHz = filterNumber(frequency), frequencyHz > 0 else {
            throw EqualizerProblem("filter frequency must be finite and positive")
        }
        let isShelf = type == .lowShelf || type == .highShelf, requiresGain = isShelf || type == .peaking
        guard let gainDB = fields[3].isEmpty && !requiresGain ? 0 : filterNumber(fields[3]) else {
            throw EqualizerProblem("filter requires a finite gain")
        }
        try requireEQ(fields[7].isEmpty || (spelling == "MODAL" && filterNumber(fields[7]) != nil),
                      "malformed Filter parameters")
        let frequencyReference: EqualizerShelfFrequency = isShelf && !spelling.hasSuffix("C") ? .corner : .center
        let shape: EqualizerFilterShape
        if !fields[1].isEmpty {
            guard isShelf, fields[6].isEmpty, let slope = filterNumber(fields[1]), slope > 0 else {
                throw EqualizerProblem("shelf slope must be positive and used by itself on a shelf filter")
            }
            shape = .shelfSlope(normalized: slope / 12, frequency: frequencyReference)
        } else if !fields[4].isEmpty {
            guard let q = filterNumber(fields[6]), q > 0 else { throw EqualizerProblem("filter Q must be finite and positive") }
            shape = .q(q, frequency: frequencyReference)
        } else if !fields[5].isEmpty {
            guard !isShelf, let bandwidth = filterNumber(fields[6]), bandwidth > 0 else {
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
        return EqualizerFilter(sourceLine: lineNumber, isEnabled: isEnabled, type: type,
                               frequencyHz: frequencyHz, gainDB: gainDB, shape: shape)
    }
    private static func filterNumber(_ value: String) -> Double? { finiteDouble(value.replacingOccurrences(of: ",", with: ".")) }
    private static func parseGraphicPoints(_ argument: String) throws -> [EqualizerGraphicPoint] {
        let normalized = argument.contains(".") ? argument : argument.replacingOccurrences(of: ",", with: ".")
        let value = normalized.last == ";" ? normalized.dropLast() : normalized[...]
        let pairs = value.split(separator: ";", maxSplits: maximumGraphicPointCount, omittingEmptySubsequences: false)
        try requireEQ(pairs.count <= maximumGraphicPointCount,
                      "more than \(maximumGraphicPointCount) GraphicEQ points are not allowed")
        try requireEQ(!value.isEmpty, "GraphicEQ needs at least one frequency and gain pair")
        var points: [EqualizerGraphicPoint] = [], frequencies: Set<Double> = []
        for pair in pairs {
            let fields = pair.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let frequencyHz = finiteDouble(fields[0]), frequencyHz >= 0,
                  let gainDB = finiteDouble(fields[1]) else {
                throw EqualizerProblem("GraphicEQ needs pairs of non-negative frequencies and finite gains")
            }
            guard frequencies.insert(frequencyHz).inserted else {
                throw EqualizerProblem("duplicate GraphicEQ frequency \(frequencyHz) Hz")
            }
            points.append(.init(frequencyHz: frequencyHz, gainDB: gainDB))
        }
        return points.sorted { $0.frequencyHz < $1.frequencyHz }
    }

    private static func finiteDouble(_ value: some StringProtocol) -> Double? {
        guard let number = Double(value), number.isFinite else { return nil }
        return number
    }
}
