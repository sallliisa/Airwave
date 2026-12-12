import Foundation

nonisolated struct EqualizerParseIssue: Equatable {
    let lineNumber: Int?
    let reason: String
}

nonisolated struct EqualizerParseError: LocalizedError, Equatable {
    let filename: String
    let issues: [EqualizerParseIssue]

    var issueDescription: String {
        issues.map { issue in
            if let lineNumber = issue.lineNumber {
                return "line \(lineNumber): \(issue.reason)"
            }
            return issue.reason
        }.joined(separator: "; ")
    }

    var errorDescription: String? { "Could not read \(filename): \(issueDescription)" }
}

nonisolated struct EqualizerProblem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

nonisolated struct EqualizerAPOParser {
    static let maximumDataSize = 1_048_576
    static let maximumFilterCount = 64
    static let maximumGraphicCurveCount = 4
    static let maximumGraphicPointCount = 1_024

    private static let preampRegex = try! NSRegularExpression(
        pattern: #"^Preamp\s*:\s*(\S+)\s+dB$"#,
        options: [.caseInsensitive]
    )
    private static let filterDirectiveRegex = try! NSRegularExpression(
        pattern: #"^Filter(?:\s+([0-9]+))?\s*:\s*(ON|OFF)(?:\s+(.*))?$"#,
        options: [.caseInsensitive]
    )
    private static let filterParametersRegex = try! NSRegularExpression(
        pattern: #"^([a-z]+)(?:\s+(\S+?)\s*dB)?\s+Fc\s*((?:\S|\u00A0)+?)\s*H\s*z(?:\s+Gain\s*(\S+?)\s*dB)?(?:\s+(?:(Q)|(BW\s+Oct))\s*(\S+))?(?:\s+T60\s+target\s+(\S+)\s*ms)?$"#,
        options: [.caseInsensitive]
    )
    private static let graphicRegex = try! NSRegularExpression(
        pattern: #"^GraphicEQ\s*:\s*(.*)$"#,
        options: [.caseInsensitive]
    )

    static func parse(
        data: Data, filename: String, fileBoundaries: [EqualizerConfigFiles.ScopeBoundary] = [],
        assets: [Int: EqualizerConvolutionAsset] = [:], allowDeferred: Bool = true
    ) throws -> EqualizerDefinition {
        func fail(_ reason: String) -> EqualizerParseError {
            EqualizerParseError(filename: filename, issues: [.init(lineNumber: nil, reason: reason)])
        }
        guard data.count <= maximumDataSize else { throw fail("file exceeds the 1 MiB limit") }
        guard var source = String(data: data, encoding: .utf8) else { throw fail("file is not valid UTF-8") }
        if source.first == "\u{FEFF}" { source.removeFirst() }
        if allowDeferred && EqualizerConfigProgram.needsEvaluation(source) {
            let program = EqualizerConfigProgram(
                data: Data(source.utf8), filename: filename, fileBoundaries: fileBoundaries, assets: assets
            )
            try program.validate()
            return EqualizerDefinition(directives: [], program: program)
        }

        var filterDeclarationCount = 0
        var iirOrder = 0
        var graphicDeclarationCount = 0
        var stereoDeclarationCount = 0
        var directives: [EqualizerDirective] = []
        var issues: [EqualizerParseIssue] = []
        let boundaries = Dictionary(grouping: fileBoundaries, by: \.line)
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)

        func parseLine(_ line: String, at number: Int) throws -> EqualizerDirective? {
            if let fields = captures(for: preampRegex, in: line) {
                guard let gain = filterNumber(fields[0]) else { throw EqualizerProblem("Preamp must be a finite number") }
                return .preamp(gain)
            }
            let key = line.lowercased()
            if key.hasPrefix("graphiceq") {
                graphicDeclarationCount += 1
                guard graphicDeclarationCount <= maximumGraphicCurveCount else {
                    throw EqualizerProblem("more than \(maximumGraphicCurveCount) GraphicEQ declarations are not allowed")
                }
                guard let fields = captures(for: graphicRegex, in: line) else {
                    throw EqualizerProblem("malformed GraphicEQ directive")
                }
                return try .graphic(.init(sourceLine: number, points: parseGraphicPoints(fields[0])))
            }
            if key.hasPrefix("filter") {
                filterDeclarationCount += 1
                guard filterDeclarationCount <= maximumFilterCount else {
                    throw EqualizerProblem("more than 64 filter declarations are not allowed")
                }
                guard let fields = captures(for: filterDirectiveRegex, in: line) else {
                    throw EqualizerProblem("malformed Filter directive")
                }
                let enabled = fields[1].lowercased() == "on"
                let argument = fields[2]
                if argument.lowercased() == "none" { return nil }
                if argument.split(maxSplits: 1, whereSeparator: \.isWhitespace).first?.caseInsensitiveCompare("IIR") == .orderedSame {
                    guard enabled else { return nil }
                    let filter = try EqualizerCustomIIR(argument, sourceLine: number)
                    iirOrder += filter.feedback.count
                    guard iirOrder <= EqualizerCustomIIR.maximumCombinedOrder else {
                        throw EqualizerProblem("combined custom IIR order exceeds \(EqualizerCustomIIR.maximumCombinedOrder)")
                    }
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
                    stereoDeclarationCount += 1
                    guard stereoDeclarationCount <= 64 else {
                        throw EqualizerProblem("more than 64 stereo commands are not allowed")
                    }
                    return .stereo(stereo, line: number)
                }
            }
            throw EqualizerProblem(key.hasPrefix("preamp") ? "malformed Preamp directive" : "unsupported directive")
        }

        for index in 0...lines.count {
            let number = index + 1
            for event in boundaries[number] ?? [] { directives.append(event.directive) }
            guard index < lines.count else { break }
            let line = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            do {
                if let directive = try parseLine(line, at: number) { directives.append(directive) }
            } catch {
                issues.append(.init(lineNumber: number, reason: error.localizedDescription))
            }
        }

        if allowDeferred && issues.isEmpty && !directives.contains(where: isEffective) {
            issues.append(.init(
                lineNumber: nil,
                reason: "effective configuration must contain a non-zero preamp, an enabled filter, a GraphicEQ curve, Copy, or Delay"
            ))
        }
        guard issues.isEmpty else {
            throw EqualizerParseError(filename: filename, issues: issues)
        }
        return EqualizerDefinition(directives: directives)
    }

    private static func isEffective(_ directive: EqualizerDirective) -> Bool {
        switch directive {
        case .preamp(let gainDB): gainDB != 0
        case .parametric(let filter): filter.isEnabled
        case .graphic, .convolution, .iir: true
        case .stereo(.channel, _), .enterInclude, .leaveInclude: false
        case .stereo: true
        }
    }

    private static let filterTypes: [String: EqualizerFilterType] = [
        "PK": .peaking, "PEQ": .peaking, "MODAL": .peaking,
        "LP": .lowPass, "LPQ": .lowPass, "HP": .highPass, "HPQ": .highPass,
        "BP": .bandPass, "NO": .notch, "AP": .allPass,
        "LS": .lowShelf, "LSC": .lowShelf, "HS": .highShelf, "HSC": .highShelf
    ]

    private static func parseFilter(
        _ argument: String,
        lineNumber: Int,
        isEnabled: Bool
    ) throws -> EqualizerFilter {
        guard let fields = captures(for: filterParametersRegex, in: argument) else {
            throw EqualizerProblem("malformed Filter parameters")
        }
        let spelling = fields[0].uppercased()
        guard let type = filterTypes[spelling] else { throw EqualizerProblem("unsupported filter type \(fields[0])") }
        let frequency = fields[2].replacingOccurrences(of: "\u{00A0}", with: "")
        guard let frequencyHz = filterNumber(frequency), frequencyHz > 0 else {
            throw EqualizerProblem("filter frequency must be finite and positive")
        }
        let isShelf = type == .lowShelf || type == .highShelf
        let requiresGain = isShelf || type == .peaking
        guard let gainDB = fields[3].isEmpty && !requiresGain ? 0 : filterNumber(fields[3]) else {
            throw EqualizerProblem("filter requires a finite gain")
        }
        guard fields[7].isEmpty || (spelling == "MODAL" && filterNumber(fields[7]) != nil) else {
            throw EqualizerProblem("malformed Filter parameters")
        }

        let frequencyReference: EqualizerShelfFrequency = isShelf && !spelling.hasSuffix("C") ? .corner : .center
        let shape: EqualizerFilterShape
        if !fields[1].isEmpty {
            guard isShelf, fields[6].isEmpty,
                  let slope = filterNumber(fields[1]), slope > 0 else {
                throw EqualizerProblem("shelf slope must be positive and used by itself on a shelf filter")
            }
            shape = .shelfSlope(normalized: slope / 12, frequency: frequencyReference)
        } else if !fields[4].isEmpty {
            guard let q = filterNumber(fields[6]), q > 0 else {
                throw EqualizerProblem("filter Q must be finite and positive")
            }
            shape = .q(q, frequency: frequencyReference)
        } else if !fields[5].isEmpty {
            guard !isShelf, let bandwidth = filterNumber(fields[6]), bandwidth > 0 else {
                throw EqualizerProblem("filter octave bandwidth must be positive and used on a non-shelf filter")
            }
            shape = .bandwidthOctaves(bandwidth)
        } else {
            switch type {
            case .peaking, .allPass:
                throw EqualizerProblem("filter requires Q or octave bandwidth")
            case .lowShelf, .highShelf:
                // Equalizer APO uses a center frequency for a shelf with no explicit slope or Q.
                shape = .shelfSlope(normalized: 0.9, frequency: .center)
            case .lowPass, .highPass, .bandPass:
                shape = .q(sqrt(0.5))
            case .notch:
                shape = .q(30)
            }
        }
        return EqualizerFilter(
            sourceLine: lineNumber,
            isEnabled: isEnabled,
            type: type,
            frequencyHz: frequencyHz,
            gainDB: gainDB,
            shape: shape
        )
    }

    private static func filterNumber(_ value: String) -> Double? {
        finiteDouble(value.replacingOccurrences(of: ",", with: "."))
    }

    private static func parseGraphicPoints(_ argument: String) throws -> [EqualizerGraphicPoint] {
        let normalized = argument.contains(".") ? argument : argument.replacingOccurrences(of: ",", with: ".")
        let value = normalized.last == ";" ? normalized.dropLast() : normalized[...]
        let pairs = value.split(
            separator: ";",
            maxSplits: maximumGraphicPointCount,
            omittingEmptySubsequences: false
        )
        guard pairs.count <= maximumGraphicPointCount else {
            throw EqualizerProblem("more than \(maximumGraphicPointCount) GraphicEQ points are not allowed")
        }

        guard !value.isEmpty else {
            throw EqualizerProblem("GraphicEQ needs at least one frequency and gain pair")
        }

        var points: [EqualizerGraphicPoint] = []
        var frequencies: Set<Double> = []
        for pair in pairs {
            let fields = pair.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 2,
                  let frequencyHz = finiteDouble(fields[0]), frequencyHz >= 0,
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

    private static func captures(for regex: NSRegularExpression, in line: String) -> [String]? {
        let fullRange = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: fullRange), match.range == fullRange else {
            return nil
        }
        return (1..<match.numberOfRanges).map { index in
            let range = match.range(at: index)
            guard range.location != NSNotFound, let swiftRange = Range(range, in: line) else { return "" }
            return String(line[swiftRange])
        }
    }
}
