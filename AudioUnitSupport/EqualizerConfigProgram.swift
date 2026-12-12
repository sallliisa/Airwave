import Foundation

nonisolated struct EqualizerConfigContext {
    let sampleRate: Double, inputChannelCount: Int
    let deviceName, deviceUID: String
}

nonisolated struct EqualizerAPOParser: Equatable {
    enum Line: Equatable {
        case command(Int, CommandLine)
        case scope(Int, entering: Bool)
    }
    let filename: String
    var lines: [Line] = [], locations: [EqualizerConfigFiles.SourceLocation] = []
    var assets: [Int: EqualizerConvolutionAsset] = [:]
    var lineCount = 0

    func issue(_ number: Int, _ reason: String) -> EqualizerParseIssue {
        guard locations.indices.contains(number - 1) else { return .init(lineNumber: number, reason: reason) }
        let source = locations[number - 1]
        if source.filename == filename { return .init(lineNumber: source.lineNumber, reason: reason) }
        return .init(lineNumber: nil, reason: "\(source.filename), line \(source.lineNumber): \(reason)")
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
            return .command(index + 1, CommandLine(name: name, parameters: value))
        }
        return Self(filename: filename, lines: commands, lineCount: lines.count)
    }

    func parse(allowDeferred: Bool = true) throws -> EqualizerDefinition {
        if allowDeferred {
            for case let .command(_, command) in lines where command.kind != nil || command.parameters?.contains("`") == true {
                _ = try process(context: nil)
                return EqualizerDefinition(directives: [], sourceLocations: locations, program: self)
            }
        }
        return try decode(lines, requireEffective: allowDeferred)
    }

    func resolve(context: EqualizerConfigContext) throws -> EqualizerDefinition {
        var resolved = self
        resolved.locations = []
        return try resolved.decode(resolved.process(context: context), requireEffective: false)
    }

    private func process(context: EqualizerConfigContext?) throws -> [Line] {
        var expression = context.map(EqualizerConfigExpression.init)
        var scopes: [Scope] = [], branches: [Branch] = []
        var deviceMatches = true, stageMatches = true
        var output = [Line]()
        var commandCount = 0, bytes = lineCount - 1
        func fail(_ line: Int, _ reason: String) -> EqualizerParseError {
            EqualizerParseError(filename: filename, issues: [issue(line, reason)])
        }
        func condition(_ argument: String, when enabled: Bool) throws -> Bool {
            if context == nil { try EqualizerConfigExpression.validateSyntax(argument) }
            return enabled ? try expression?.evaluate(argument).boolValue ?? false : false
        }
        for item in lines {
            let scopeEnabled = scopes.last?.enabled ?? true
            let branchActive = scopeEnabled && deviceMatches && (branches.last?.active ?? true)
            let lineNumber: Int, command: CommandLine
            switch item {
            case .command(let number, let value): (lineNumber, command) = (number, value)
            case .scope(let lineNumber, let entering):
                if entering {
                    scopes.append(Scope(branchCount: branches.count, deviceMatches: deviceMatches,
                                        stageMatches: stageMatches, enabled: branchActive))
                } else {
                    guard let previous = scopes.popLast(), branches.count == previous.branchCount else {
                        throw fail(lineNumber, "An If block must end in the file where it starts.")
                    }
                    deviceMatches = previous.deviceMatches
                    stageMatches = previous.stageMatches
                }
                if context != nil { output.append(item) }
                continue
            }
            commandCount += 1
            guard commandCount <= 1_024 else { throw fail(lineNumber, "Config has more than 1,024 commands.") }
            let argument = command.parameters ?? "", minimumDepth = scopes.last?.branchCount ?? 0
            let last = branches.count - 1
            let canContinue = last >= minimumDepth && !branches[last].hasElse
            do {
                switch command.kind {
                case .if:
                    try requireEQ(!argument.isEmpty && branches.count < 32,
                                  "If requires an expression and supports at most 32 nesting levels.")
                    let match = try condition(argument, when: branchActive)
                    branches.append(Branch(openingLine: lineNumber, active: match, canMatch: branchActive && !match))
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
                    try requireEQ(branches.count > minimumDepth && argument.isEmpty,
                                  "EndIf must close a preceding If, with no argument.")
                    branches.removeLast()
                case .device:
                    let patterns = argument.lowercased().split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                    try requireEQ(patterns.contains(where: { !$0.isEmpty }), "Device requires a selector.")
                    if scopeEnabled, let context {
                        let identity = "\(context.deviceName) \(context.deviceUID)".lowercased()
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
                    if context == nil && !argument.contains("`") { try EqualizerConfigExpression.validateSyntax(argument) }
                    if branchActive, let expanded = try expression?.expandInline(argument) {
                        _ = try expression?.evaluate(expanded)
                    }
                case nil:
                    guard branchActive, stageMatches, context != nil else { continue }
                    bytes += command.name.utf8.count
                    if command.parameters != nil, let expanded = try expression?.expandInline(argument) {
                        try requireEQ(!expanded.contains(where: \.isNewline), "Inline expressions must expand to a single line.")
                        bytes += 2 + expanded.utf8.count
                        let value = expanded.trimmingCharacters(in: .whitespaces)
                        output.append(.command(lineNumber, CommandLine(name: command.name, parameters: value)))
                    } else { output.append(item) }
                }
            } catch { throw fail(lineNumber, error.localizedDescription) }
        }
        if let opening = branches.last { throw fail(opening.openingLine, "If must end with EndIf.") }
        try Self.checkSize(bytes, filename: filename)
        return output
    }

    fileprivate enum Command: String {
        case `if`, elseIf = "elseif", `else`, endIf = "endif", eval, device, stage
    }
    struct CommandLine: Equatable {
        let name: String, parameters: String?
        var key: String { name.lowercased() }
        var dependency: String? { ["include", "convolution"].contains(key) ? parameters : nil }
        fileprivate var kind: Command? { parameters == nil ? nil : Command(rawValue: key) }
    }

    private struct Scope {
        let branchCount: Int
        let deviceMatches, stageMatches, enabled: Bool
    }

    private struct Branch {
        let openingLine: Int
        var active, canMatch: Bool
        var hasElse = false
    }
}
