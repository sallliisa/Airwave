import Foundation

nonisolated enum EqualizerFilterType { case peaking, lowPass, highPass, bandPass, notch, allPass, lowShelf, highShelf }
nonisolated enum EqualizerShelfFrequency { case center, corner }
nonisolated enum EqualizerFilterShape {
    case q(Double, frequency: EqualizerShelfFrequency = .center)
    case bandwidthOctaves(Double)
    case shelfSlope(normalized: Double, frequency: EqualizerShelfFrequency)
}

nonisolated struct EqualizerFilter {
    let sourceLine: Int, type: EqualizerFilterType
    let frequencyHz, gainDB: Double
    let shape: EqualizerFilterShape
}

nonisolated struct EqualizerGraphicPoint { let frequencyHz, gainDB: Double }
nonisolated struct EqualizerConvolutionAsset {
    let sourceLine: Int, filename: String
    let sampleRate: Double, channels: [[Float]]
}

nonisolated enum EqualizerDirective {
    case preamp(Double), parametric(EqualizerFilter)
    case graphic(sourceLine: Int, points: [EqualizerGraphicPoint])
    case channel(EqualizerStereoChannels), copy([EqualizerCopyAssignment]), delay(EqualizerDelay, line: Int)
    case convolution(EqualizerConvolutionAsset), iir(EqualizerCustomIIR), enterInclude, leaveInclude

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

nonisolated struct EqualizerDefinition {
    let directives: [EqualizerDirective]
    var sourceLocations: [EqualizerConfigFiles.SourceLocation] = []
    var program: EqualizerAPOParser?
    var preampDB: Double { directives.reduce(0) { if case .preamp(let g) = $1 { $0 + g } else { $0 } } }
}

nonisolated struct EqualizerConfigContext {
    let sampleRate: Double, inputChannelCount: Int
    let deviceName, deviceUID: String
}

nonisolated struct EqualizerParseIssue: Equatable { let lineNumber: Int?, reason: String }
nonisolated struct EqualizerParseError: LocalizedError, Equatable {
    let filename: String, issues: [EqualizerParseIssue]
    var errorDescription: String? {
        let details = issues.map { issue in issue.lineNumber.map { "line \($0): \(issue.reason)" } ?? issue.reason }
            .joined(separator: "; ")
        return "Could not read \(filename): \(details)"
    }
}

nonisolated struct EqualizerProblem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

nonisolated func requireEQ(_ valid: Bool, _ message: @autoclosure () -> String) throws {
    guard valid else { throw EqualizerProblem(message()) }
}

nonisolated struct EqualizerAPOParser {
    static let maximumDataSize = 1_048_576, maximumFilterCount = 64
    static let maximumGraphicCurveCount = 4, maximumGraphicPointCount = 1_024
    fileprivate enum Command: String { case `if`, elseIf = "elseif", `else`, endIf = "endif", eval, device, stage }

    struct Line {
        indirect enum Attachment { case include([Line]), impulse(EqualizerConvolutionAsset) }
        var number: Int
        let name: String
        var parameters: String?
        var attachment: Attachment?
        var key: String { name.lowercased() }
        var dependency: String? { ["include", "convolution"].contains(key) ? parameters : nil }
        fileprivate var kind: Command? { parameters == nil ? nil : Command(rawValue: key) }
        var deferred: Bool {
            if case .include(let lines) = attachment { return lines.contains(where: \.deferred) }
            return kind != nil || parameters?.contains("`") == true
        }
    }

    let filename: String
    var lines: [Line] = [], locations: [EqualizerConfigFiles.SourceLocation] = []
    var lineCount = 0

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

    static func read(_ source: String, filename: String) -> Self {
        let text = source.first == "\u{FEFF}" ? source.dropFirst() : source[...]
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let commands = lines.enumerated().compactMap { index, raw -> Line? in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
            return Line(number: index + 1, name: name, parameters: value)
        }
        return Self(filename: filename, lines: commands, lineCount: lines.count)
    }

    func parse(allowDeferred: Bool = true, context: EqualizerConfigContext? = nil) throws -> EqualizerDefinition {
        let deferred = context != nil || (allowDeferred && lines.contains(where: \.deferred))
        let validating = deferred && context == nil
        let identity = context.map { "\($0.deviceName) \($0.deviceUID)".lowercased() }
        var expression = context.map(EqualizerConfigExpression.init)
        var decoder = Decoder(), issues = [EqualizerParseIssue]()
        var commandCount = 0, bytes = lineCount - 1
        func report(_ number: Int, _ reason: String) -> EqualizerParseIssue {
            guard context == nil, locations.indices.contains(number - 1) else { return .init(lineNumber: number, reason: reason) }
            let source = locations[number - 1]
            if source.filename == filename { return .init(lineNumber: source.lineNumber, reason: reason) }
            return .init(lineNumber: nil, reason: "\(source.filename), line \(source.lineNumber): \(reason)")
        }
        func fail(_ line: Int, _ reason: String) -> EqualizerParseError {
            EqualizerParseError(filename: filename, issues: [report(line, reason)])
        }
        func condition(_ argument: String, when enabled: Bool) throws -> Bool {
            if validating { try EqualizerConfigExpression.validateSyntax(argument) }
            return enabled ? try expression?.evaluate(argument).boolValue ?? false : false
        }
        func visit(_ lines: [Line], enabled: Bool = true, stage: Bool = true, depth: Int = 0, root: Bool = true) throws {
            var branches: [(openingLine: Int, active: Bool, canMatch: Bool, hasElse: Bool)] = []
            var stageMatches = stage, deviceMatches = true
            for var command in lines {
                let branchActive = enabled && deviceMatches && (branches.last?.active ?? true)
                if case .include(let child) = command.attachment {
                    decoder.directives.append(.enterInclude)
                    try visit(child, enabled: branchActive, stage: stageMatches, depth: depth + branches.count, root: false)
                    decoder.directives.append(.leaveInclude)
                    continue
                }
                commandCount += 1
                guard !deferred || commandCount <= 1_024 else { throw fail(command.number, "Config has more than 1,024 commands.") }
                let argument = command.parameters ?? "", last = branches.count - 1
                let canContinue = branches.last?.hasElse == false
                do {
                    switch deferred ? command.kind : nil {
                    case .if:
                        try requireEQ(!argument.isEmpty && depth + branches.count < 32,
                                      "If requires an expression and supports at most 32 nesting levels.")
                        let match = try condition(argument, when: branchActive)
                        branches.append((command.number, match, branchActive && !match, false))
                    case .elseIf:
                        try requireEQ(canContinue && !argument.isEmpty, "ElseIf requires an expression and a preceding If.")
                        let match = try condition(argument, when: branches[last].canMatch && deviceMatches)
                        branches[last].active = match
                        if match { branches[last].canMatch = false }
                    case .else:
                        try requireEQ(canContinue && argument.isEmpty, "Else must follow If or ElseIf, with no argument.")
                        branches[last].active = branches[last].canMatch
                        branches[last].hasElse = true
                    case .endIf:
                        try requireEQ(!branches.isEmpty && argument.isEmpty, "EndIf must close a preceding If, with no argument.")
                        branches.removeLast()
                    case .device:
                        let patterns = argument.lowercased().split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                        try requireEQ(patterns.contains(where: { !$0.isEmpty }), "Device requires a selector.")
                        if enabled, let identity {
                            deviceMatches = patterns.contains { pattern in
                                let words = pattern.split(whereSeparator: \.isWhitespace)
                                return pattern == "all" || (!words.isEmpty && words.allSatisfy { identity.contains($0) })
                            }
                        }
                    case .stage:
                        let stages = argument.lowercased().split(whereSeparator: \.isWhitespace)
                        try requireEQ(!stages.isEmpty && stages.allSatisfy({ ["post-mix", "pre-mix", "capture"].contains($0) }),
                                      "Stage requires post-mix, pre-mix, or capture.")
                        if branchActive && context != nil { stageMatches = stages.contains("post-mix") }
                    case .eval:
                        try requireEQ(!argument.isEmpty, "Eval requires an expression.")
                        if validating && !argument.contains("`") { try EqualizerConfigExpression.validateSyntax(argument) }
                        if branchActive, let expanded = try expression?.expandInline(argument) {
                            _ = try expression?.evaluate(expanded)
                        }
                    case nil:
                        guard branchActive, stageMatches, !validating else { continue }
                        bytes += command.name.utf8.count
                        if command.parameters != nil, let expanded = try expression?.expandInline(argument) {
                            try requireEQ(!expanded.contains(where: \.isNewline), "Inline expressions must expand to a single line.")
                            bytes += 2 + expanded.utf8.count
                            command.parameters = expanded.trimmingCharacters(in: .whitespaces)
                        }
                        do { try decoder.append(command) }
                        catch { issues.append(report(command.number, error.localizedDescription)) }
                    }
                } catch { throw fail(command.number, error.localizedDescription) }
            }
            if let opening = branches.last {
                if !root { throw fail(commandCount + 1, "An If block must end in the file where it starts.") }
                throw fail(opening.openingLine, "If must end with EndIf.")
            }
        }
        try visit(lines)
        if deferred { try Self.checkSize(bytes, filename: filename) }
        guard issues.isEmpty else { throw EqualizerParseError(filename: filename, issues: issues) }
        if allowDeferred && !deferred && !decoder.directives.contains(where: \.isEffective) {
            throw Self.failure(filename, "effective configuration must contain a non-zero preamp, an enabled filter, a GraphicEQ curve, Copy, or Delay")
        }
        return EqualizerDefinition(directives: validating ? [] : decoder.directives, sourceLocations: locations,
                                   program: validating ? self : nil)
    }

    private struct Decoder {
        var filters = 0, iirOrder = 0, curves = 0, stereoCommands = 0
        var directives: [EqualizerDirective] = []
        mutating func append(_ command: Line) throws {
            let key = command.key, number = command.number
            if key == "preamp", let match = command.parameters?.wholeMatch(of: #/(?i)(\S+)\s+dB/#) {
                guard let gain = filterNumber(match.1) else { throw EqualizerProblem("Preamp must be a finite number") }
                directives.append(.preamp(gain))
            } else if key.hasPrefix("graphiceq") {
                curves += 1
                try requireEQ(curves <= maximumGraphicCurveCount, "more than \(maximumGraphicCurveCount) GraphicEQ declarations are not allowed")
                guard key == "graphiceq", let argument = command.parameters else { throw EqualizerProblem("malformed GraphicEQ directive") }
                directives.append(.graphic(sourceLine: number, points: try parseGraphicPoints(argument)))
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
        "LS": .lowShelf, "LSC": .lowShelf, "HS": .highShelf, "HSC": .highShelf]
    private static func parseFilter(_ argument: String, lineNumber: Int) throws -> EqualizerFilter {
        let pattern = #/(?i)([a-z]+)(?:\s+(\S+?)\s*dB)?\s+Fc\s*((?:\S|\u{00A0})+?)\s*H\s*z(?:\s+Gain\s*(\S+?)\s*dB)?(?:\s+(Q|BW\s+Oct)\s*(\S+))?(?:\s+T60\s+target\s+(\S+)\s*ms)?/#
        guard let match = argument.wholeMatch(of: pattern) else { throw EqualizerProblem("malformed Filter parameters") }
        let name = String(match.1), spelling = name.uppercased()
        guard let type = filterTypes[spelling] else { throw EqualizerProblem("unsupported filter type \(name)") }
        let frequency = match.3.replacingOccurrences(of: "\u{00A0}", with: "")
        guard let frequencyHz = filterNumber(frequency), frequencyHz > 0 else {
            throw EqualizerProblem("filter frequency must be finite and positive")
        }
        let isShelf = type == .lowShelf || type == .highShelf, requiresGain = isShelf || type == .peaking
        guard let gainDB = (match.4 == nil && !requiresGain) ? 0 : match.4.flatMap(filterNumber) else {
            throw EqualizerProblem("filter requires a finite gain")
        }
        try requireEQ(match.7 == nil || (spelling == "MODAL" && match.7.flatMap(filterNumber) != nil), "malformed Filter parameters")
        let frequencyReference: EqualizerShelfFrequency = isShelf && !spelling.hasSuffix("C") ? .corner : .center
        let shape: EqualizerFilterShape
        if let slope = match.2 {
            guard isShelf, match.6 == nil, let value = filterNumber(slope), value > 0 else {
                throw EqualizerProblem("shelf slope must be positive and used by itself on a shelf filter")
            }
            shape = .shelfSlope(normalized: value / 12, frequency: frequencyReference)
        } else if match.5?.uppercased() == "Q" {
            guard let q = match.6.flatMap(filterNumber), q > 0 else { throw EqualizerProblem("filter Q must be finite and positive") }
            shape = .q(q, frequency: frequencyReference)
        } else if let width = match.6 {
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
        return EqualizerFilter(sourceLine: lineNumber, type: type, frequencyHz: frequencyHz, gainDB: gainDB, shape: shape)
    }
    private static func filterNumber(_ value: some StringProtocol) -> Double? { finiteDouble(value.replacingOccurrences(of: ",", with: ".")) }
    private static func parseGraphicPoints(_ argument: String) throws -> [EqualizerGraphicPoint] {
        let normalized = argument.contains(".") ? argument : argument.replacingOccurrences(of: ",", with: ".")
        let value = normalized.last == ";" ? normalized.dropLast() : normalized[...]
        let pairs = value.split(separator: ";", maxSplits: maximumGraphicPointCount, omittingEmptySubsequences: false)
        try requireEQ(pairs.count <= maximumGraphicPointCount, "more than \(maximumGraphicPointCount) GraphicEQ points are not allowed")
        try requireEQ(!value.isEmpty, "GraphicEQ needs at least one frequency and gain pair")
        var frequencies = Set<Double>()
        return try pairs.map { pair in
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
