import Foundation

nonisolated struct EqualizerConfigContext {
    let sampleRate: Double, inputChannelCount: Int
    let deviceName, deviceUID: String
}

nonisolated struct EqualizerAPOParser: Equatable {
    fileprivate enum Command: String {
        case `if`, elseIf = "elseif", `else`, endIf = "endif", eval, device, stage
    }
    struct Line: Equatable {
        indirect enum Attachment: Equatable {
            case include([Line]), impulse(EqualizerConvolutionAsset)
        }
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
            var branches = [Branch](), stageMatches = stage, deviceMatches = true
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
                        branches.append(Branch(openingLine: command.number, active: match, canMatch: branchActive && !match))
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
                        try requireEQ(!branches.isEmpty && argument.isEmpty,
                                      "EndIf must close a preceding If, with no argument.")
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

    private struct Branch {
        let openingLine: Int
        var active, canMatch: Bool
        var hasElse = false
    }
}
