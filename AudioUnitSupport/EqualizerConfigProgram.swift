import Foundation

nonisolated struct EqualizerConfigContext {
    let sampleRate: Double, inputChannelCount: Int
    let deviceName, deviceUID: String
}

nonisolated struct EqualizerConfigProgram: Equatable {
    enum Line: Equatable {
        case command(Int, String)
        case scope(Int, entering: Bool)
    }
    let lines: [Line], filename: String
    let assets: [Int: EqualizerConvolutionAsset]
    let lineCount: Int
    static func needsEvaluation(_ item: Line) -> Bool {
        guard case .command(_, let line) = item, let command = CommandLine(line) else { return false }
        return Command(rawValue: command.key) != nil || command.parameters.contains("`")
    }
    func validate() throws { _ = try process(context: nil) }
    func resolve(context: EqualizerConfigContext) throws -> EqualizerDefinition {
        try EqualizerAPOParser.parse(lines: process(context: context), filename: filename,
                                     assets: assets, allowDeferred: false, lineCount: lineCount)
    }

    private func process(context: EqualizerConfigContext?) throws -> [Line] {
        var expression = context.map(EqualizerConfigExpression.init)
        var scopes: [Scope] = [], branches: [Branch] = []
        var deviceMatches = true, stageMatches = true
        var output = [Line]()
        var commandCount = 0
        func fail(_ line: Int, _ reason: String) -> EqualizerParseError {
            EqualizerParseError(filename: filename, issues: [.init(lineNumber: line, reason: reason)])
        }
        func condition(_ argument: String, when enabled: Bool) throws -> Bool {
            if context == nil { try EqualizerConfigExpression.validateSyntax(argument) }
            return enabled ? try expression?.evaluate(argument).boolValue ?? false : false
        }
        for item in lines {
            let lineNumber: Int, line: String
            switch item {
            case .command(let number, let text): (lineNumber, line) = (number, text)
            case .scope(let lineNumber, let entering):
                if entering {
                    let enabled = (scopes.last?.enabled ?? true) && deviceMatches && (branches.last?.active ?? true)
                    scopes.append(Scope(branchCount: branches.count, deviceMatches: deviceMatches,
                                        stageMatches: stageMatches, enabled: enabled))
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
            let command = CommandLine(line)
            let argument = command?.parameters ?? "", scopeEnabled = scopes.last?.enabled ?? true
            let branchActive = scopeEnabled && deviceMatches && (branches.last?.active ?? true)
            let active = branchActive && stageMatches, minimumDepth = scopes.last?.branchCount ?? 0
            let last = branches.count - 1
            let canContinue = last >= minimumDepth && !branches[last].hasElse
            do {
                switch command.flatMap({ Command(rawValue: $0.key) }) {
                case .if:
                    try requireEQ(!argument.isEmpty && branches.count < 32,
                                  "If requires an expression and supports at most 32 nesting levels.")
                    let match = try condition(argument, when: branchActive)
                    branches.append(Branch(openingLine: lineNumber, parentActive: branchActive, active: match, hasMatched: match))
                case .elseIf:
                    try requireEQ(canContinue && !argument.isEmpty, "ElseIf requires an expression and a preceding If.")
                    let eligible = branches[last].parentActive && scopeEnabled && deviceMatches && !branches[last].hasMatched
                    let match = try condition(argument, when: eligible)
                    branches[last].active = match
                    if match { branches[last].hasMatched = true }
                case .else:
                    try requireEQ(canContinue && argument.isEmpty, "Else must follow If or ElseIf, with no argument.")
                    branches[last].active = branches[last].parentActive && !branches[last].hasMatched
                    branches[last].hasElse = true
                case .endIf:
                    try requireEQ(branches.count > minimumDepth && argument.isEmpty,
                                  "EndIf must close a preceding If, with no argument.")
                    branches.removeLast()
                case .device:
                    let patterns = argument.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                    try requireEQ(patterns.contains(where: { !$0.isEmpty }), "Device requires a selector.")
                    if scopeEnabled, let context {
                        let identity = "\(context.deviceName) \(context.deviceUID)".lowercased()
                        deviceMatches = patterns.contains { pattern in
                            let words = pattern.lowercased().split(whereSeparator: \.isWhitespace)
                            return pattern.lowercased() == "all" || (!words.isEmpty && words.allSatisfy { identity.contains($0) })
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
                    guard active, context != nil else { continue }
                    guard let command, let expanded = try expression?.expandInline(argument) else {
                        output.append(item)
                        continue
                    }
                    try requireEQ(!expanded.contains(where: \.isNewline), "Inline expressions must expand to a single line.")
                    output.append(.command(lineNumber, "\(command.originalKey): \(expanded)"))
                }
            } catch { throw fail(lineNumber, error.localizedDescription) }
        }
        if let opening = branches.last { throw fail(opening.openingLine, "If must end with EndIf.") }
        return output
    }

    private enum Command: String {
        case `if`, elseIf = "elseif", `else`, endIf = "endif", eval, device, stage
    }
    struct CommandLine {
        let originalKey, key, parameters: String
        init?(_ line: String) {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            originalKey = line[..<colon].trimmingCharacters(in: .whitespaces)
            key = originalKey.lowercased()
            parameters = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }

    private struct Scope {
        let branchCount: Int
        let deviceMatches, stageMatches, enabled: Bool
    }

    private struct Branch {
        let openingLine: Int, parentActive: Bool
        var active, hasMatched: Bool
        var hasElse = false
    }
}
