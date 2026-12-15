import Foundation

nonisolated struct EqualizerConfigExpression {
    enum Value: Equatable {
        case number(Double), bool(Bool), string(String), array([Value])
        var boolValue: Bool {
            switch self {
            case .number(let value): value != 0
            case .bool(let value): value
            case .string(let value): !value.isEmpty && value != "false" && value != "0"
            case .array(let items): !items.isEmpty
            }
        }
        var rendered: String {
            switch self {
            case .number(let value): Int64(exactly: value).map(String.init) ?? String(value)
            case .bool(let value): String(value)
            case .string(let value): value
            case .array(let items): "{" + items.map(\.rendered).joined(separator: ",") + "}"
            }
        }
        fileprivate func arraySize(depth: Int = 1) throws -> Int {
            switch self {
            case .string(let value): return value.utf8.count + 1
            case .array(let items):
                try requireEQ(depth < 32, "expression array exceeds the size limit")
                return try items.reduce(1) { try $0 + $1.arraySize(depth: depth + 1) }
            default: return 1
            }
        }
        fileprivate func number() throws -> Double {
            guard case .number(let value) = self else { throw EqualizerProblem("expected a number") }
            return value
        }
        fileprivate func string() throws -> String {
            guard case .string(let value) = self else { throw EqualizerProblem("expected a string") }
            return value
        }
        fileprivate func integer() throws -> Int64 {
            guard let integer = Int64(exactly: try number()) else { throw EqualizerProblem("expected an integer") }
            return integer
        }
    }

    private static let maximumSize = 8_192
    private let constants: [String: Value]
    private var variables: [String: Value] = [:]
    init(_ context: EqualizerConfigContext) {
        constants = [
            "e": .number(exp(1)), "pi": .number(.pi), "sampleRate": .number(context.sampleRate),
            "inputChannelCount": .number(Double(context.inputChannelCount)), "outputChannelCount": .number(2),
            "deviceName": .string(context.deviceName), "connectionName": .string(context.deviceName),
            "deviceGuid": .string(context.deviceUID), "deviceUID": .string(context.deviceUID), "stage": .string("post-mix")]
    }
    mutating func evaluate(_ source: String) throws -> Value { try run(source, active: true) }
    static func validateSyntax(_ source: String) throws {
        var dummy = Self(.init(sampleRate: 48_000, inputChannelCount: 2, deviceName: "", deviceUID: ""))
        _ = try dummy.run(source, active: false)
    }

    private mutating func run(_ source: String, active: Bool) throws -> Value {
        var parser = try Parser(source)
        var result = try parser.eval(env: &self, active: active)
        while parser.consume(";"), !parser.tokens.isEmpty { result = try parser.eval(env: &self, active: active) }
        try requireEQ(parser.tokens.isEmpty, "unexpected token in expression")
        return result
    }

    mutating func expandInline(_ argument: String) throws -> String {
        guard argument.contains("`") else { return argument }
        var text = argument[...], part = "", output = "", inline = false
        while let char = text.popFirst() {
            if char == "`" {
                output += inline ? try evaluate(part).rendered : part
                inline.toggle()
                part.removeAll(keepingCapacity: true)
            } else { part.append(char == "\\" && text.first == "`" ? text.removeFirst() : char) }
            try requireEQ(output.utf8.count <= Self.maximumSize && part.utf8.count <= Self.maximumSize,
                          "expanded expression exceeds the size limit")
        }
        try requireEQ(!inline, "unterminated inline expression")
        try requireEQ(output.utf8.count + part.utf8.count <= Self.maximumSize, "expanded expression exceeds the size limit")
        return output + part
    }

    private func value(for name: String) throws -> Value {
        guard let value = variables[name] ?? constants[name] else { throw EqualizerProblem("unknown variable \(name)") }
        return value
    }

    private mutating func assign(_ op: String, _ name: String, _ assigned: Value) throws -> Value {
        try requireEQ(constants[name] == nil, "cannot assign to \(name)")
        try requireEQ(variables[name] != nil || variables.count < 128, "expression has too many variables")
        let result = op == "=" ? assigned : try Self.apply(String(op.dropLast()), value(for: name), assigned)
        variables[name] = result
        return result
    }

    private static func apply(_ op: String, _ lhs: Value, _ rhs: Value) throws -> Value {
        switch op {
        case "xor": return .bool(lhs.boolValue != rhs.boolValue)
        case "==": return .bool(lhs == rhs)
        case "!=": return .bool(lhs != rhs)
        case "<", ">", "<=", ">=":
            if case .string(let left) = lhs, case .string(let right) = rhs { return .bool(compare(op, left, right)) }
            return try .bool(compare(op, lhs.number(), rhs.number()))
        case "+":
            if case .string = lhs { return try checkedString(lhs.rendered + rhs.rendered) }
            if case .string = rhs { return try checkedString(lhs.rendered + rhs.rendered) }
            return try finite(lhs.number() + rhs.number())
        case "-": return try finite(lhs.number() - rhs.number())
        case "*": return try finite(lhs.number() * rhs.number())
        case "/": return try finite(lhs.number() / rhs.number())
        case "^": return try finite(pow(lhs.number(), rhs.number()))
        case "&": return try .number(Double(lhs.integer() & rhs.integer()))
        case "|": return try .number(Double(lhs.integer() | rhs.integer()))
        case "<<", ">>":
            let left = try lhs.integer(), right = try rhs.integer()
            try requireEQ((0..<64).contains(right), "shift count is out of range")
            return .number(Double(op == "<<" ? left << right : left >> right))
        default: throw EqualizerProblem("unsupported operator \(op)")
        }
    }

    private static func compare<T: Comparable>(_ op: String, _ lhs: T, _ rhs: T) -> Bool {
        switch op {
        case "<": lhs < rhs
        case ">": lhs > rhs
        case "<=": lhs <= rhs
        default: lhs >= rhs
        }
    }

    private static func checkedString(_ text: String) throws -> Value {
        try requireEQ(text.utf8.count <= maximumSize, "expression string exceeds the size limit")
        return .string(text)
    }

    private static func call(_ name: String, _ arguments: [Value]) throws -> Value {
        if name == "readRegString" || name == "readRegDWORD" {
            throw EqualizerProblem("\(name) requires the Windows registry")
        }
        let unary: ((Double) -> Double)? = switch name {
        case "abs": abs
        case "sin": sin
        case "cos": cos
        case "tan": tan
        case "sinh": sinh
        case "cosh": cosh
        case "tanh": tanh
        case "ln", "log": log
        case "log10": log10
        case "exp": exp
        case "sqrt": sqrt
        default: nil
        }
        if let function = unary {
            try requireEQ(arguments.count == 1, "\(name) expects one argument")
            return try finite(function(arguments[0].number()))
        }
        switch name {
        case "min", "max", "sum":
            guard let first = arguments.first else { throw EqualizerProblem("\(name) expects at least one argument") }
            let values: [Value] = if arguments.count == 1, case .array(let items) = first { items } else { arguments }
            let numbers = try values.map { try $0.number() }
            guard let head = numbers.first else { throw EqualizerProblem("\(name) expects at least one number") }
            return switch name {
            case "min": .number(numbers.min() ?? head)
            case "max": .number(numbers.max() ?? head)
            default: try finite(numbers.reduce(0, +))
            }
        case "str2dbl", "strlen", "tolower", "toupper":
            try requireEQ(arguments.count == 1, "\(name) expects one string")
            let value = try arguments[0].string()
            switch name {
            case "str2dbl":
                guard let result = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw EqualizerProblem("str2dbl could not read a number")
                }
                return try finite(result)
            case "strlen": return .number(Double(value.utf16.count))
            default: return try checkedString(name == "tolower" ? value.lowercased() : value.uppercased())
            }
        case "sizeof":
            guard arguments.count == 1, case .array(let items) = arguments[0] else {
                throw EqualizerProblem("sizeof expects one array")
            }
            return .number(Double(items.count))
        case "regexSearch", "regexReplace": return try regex(name, arguments)
        default: throw EqualizerProblem("unsupported expression function \(name)")
        }
    }

    private static func regex(_ name: String, _ arguments: [Value]) throws -> Value {
        let searching = name == "regexSearch"
        try requireEQ(arguments.count == (searching ? 2 : 3), "\(name) expects \(searching ? 2 : 3) strings")
        let pattern = try arguments[0].string(), input = try arguments[1].string()
        let template = searching ? "" : try arguments[2].string()
        try requireEQ(pattern.utf8.count <= 512 && template.utf8.count <= 512 && input.utf8.count <= maximumSize,
                      "regular expression exceeds the size limit")
        guard let regex = try? NSRegularExpression(pattern: pattern) else { throw EqualizerProblem("invalid regular expression") }
        let source = input as NSString
        var matches: [NSTextCheckingResult] = [], progress = 0, stopped = false
        regex.enumerateMatches(in: input, options: .reportProgress, range: NSRange(location: 0, length: source.length)) {
            match, flags, stop in
            if flags.contains(.progress) { progress += 1 }
            if progress >= 8_192 || flags.contains(.internalError) {
                stopped = true
                stop.pointee = true
            } else if let match {
                matches.append(match)
                if searching { stop.pointee = true }
            }
        }
        try requireEQ(!stopped, "regular expression exceeded its work limit")
        if searching {
            guard let match = matches.first else { return .array([]) }
            var size = 0
            return try .array((0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                let capture = range.location == NSNotFound ? "" : source.substring(with: range)
                size += capture.utf8.count + 1
                try requireEQ(size <= maximumSize, "regular expression result exceeds the size limit")
                return .string(capture)
            })
        }
        var result = "", previousEnd = 0
        for match in matches {
            result += source.substring(with: NSRange(location: previousEnd, length: match.range.location - previousEnd))
            result += regex.replacementString(for: match, in: input, offset: 0, template: template)
            previousEnd = NSMaxRange(match.range)
            try requireEQ(result.utf8.count <= maximumSize, "regular expression result exceeds the size limit")
        }
        return try checkedString(result + source.substring(from: previousEnd))
    }

    private static func finite(_ value: Double) throws -> Value {
        try requireEQ(value.isFinite, "expression result is not finite")
        return .number(value)
    }

    private struct Parser {
        private static let precedence = [
            "=": 1, "+=": 1, "-=": 1, "*=": 1, "/=": 1, "?": 2,
            "or": 3, "xor": 4, "and": 5, "|": 6, "&": 7,
            "==": 8, "!=": 8, "<": 9, ">": 9, "<=": 9, ">=": 9,
            "<<": 10, ">>": 10, "+": 11, "-": 11, "*": 12, "/": 12, "^": 13
        ]
        var tokens: ArraySlice<String> = []
        init(_ source: String) throws {
            try requireEQ(source.utf8.count <= maximumSize, "expression exceeds the size limit")
            var rest = source.drop(while: \.isWhitespace)
            let number = #/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]*)(?:[eE][+-]?[0-9]*)?/#, quoted = #/"(?:[^"\\]|\\.)*"/#
            while let char = rest.first {
                try requireEQ(tokens.count < 512, "expression has too many tokens")
                let token: Substring
                if char == "\"" {
                    guard let match = rest.prefixMatch(of: quoted) else { throw EqualizerProblem("unterminated string") }
                    token = match.output
                } else if let match = rest.prefixMatch(of: number) {
                    try requireEQ(Double(match.output)?.isFinite == true, "invalid or non-finite number")
                    token = match.output
                } else if char == "_" || char.isLetter {
                    token = rest.prefix { $0 == "_" || $0.isLetter || $0.isNumber }
                } else {
                    try requireEQ("+-*/^&|=!<>?:;,(){}[]".contains(char), "unexpected character \(char) in expression")
                    token = rest.prefix(Self.precedence[String(rest.prefix(2))] == nil ? 1 : 2)
                }
                tokens.append(String(token))
                rest = rest[token.endIndex...].drop(while: \.isWhitespace)
            }
        }
        private func resolve(_ item: (value: Value, variable: String?), env: EqualizerConfigExpression, active: Bool) throws -> Value {
            guard active else { return .number(0) }
            return try item.variable.map(env.value(for:)) ?? item.value
        }
        mutating func eval(env: inout EqualizerConfigExpression, active: Bool, minimum: Int = 1) throws -> Value {
            try resolve(parse(env: &env, active: active, minimum: minimum), env: env, active: active)
        }
        mutating func parse(env: inout EqualizerConfigExpression, active: Bool, minimum: Int = 1) throws -> (value: Value, variable: String?) {
            var lhs = try primary(env: &env, active: active)
            while let op = tokens.first, let priority = Self.precedence[op], priority >= minimum {
                tokens.removeFirst()
                switch priority {
                case 1:
                    guard let name = lhs.variable else { throw EqualizerProblem("expected an assignment variable") }
                    let rhs = try eval(env: &env, active: active)
                    lhs = (active ? try env.assign(op, name, rhs) : .number(0), nil)
                case 2:
                    let takeYes = try active && resolve(lhs, env: env, active: active).boolValue
                    let yes = try eval(env: &env, active: takeYes)
                    try expect(":")
                    let no = try eval(env: &env, active: active && !takeYes, minimum: priority)
                    lhs = (takeYes ? yes : no, nil)
                default:
                    let left = try resolve(lhs, env: env, active: active), next = op == "^" ? priority : priority + 1
                    if op == "and" || op == "or" {
                        let shortCircuit = op == "and" ? !left.boolValue : left.boolValue
                        let rhs = try eval(env: &env, active: active && !shortCircuit, minimum: next)
                        lhs = (.bool(active ? (shortCircuit ? op == "or" : rhs.boolValue) : false), nil)
                    } else {
                        let rhs = try eval(env: &env, active: active, minimum: next)
                        lhs = (active ? try EqualizerConfigExpression.apply(op, left, rhs) : .number(0), nil)
                    }
                }
            }
            return lhs
        }
        private mutating func primary(env: inout EqualizerConfigExpression, active: Bool) throws -> (value: Value, variable: String?) {
            guard let token = tokens.popFirst() else { throw EqualizerProblem("expected an expression") }
            var result: (value: Value, variable: String?)
            switch token {
            case "(":
                if let type = tokens.first, type == "int" || type == "float", tokens.dropFirst().first == ")" {
                    tokens.removeFirst(2)
                    let value = try eval(env: &env, active: active, minimum: 13)
                    let converted = active ? try EqualizerConfigExpression.finite(type == "int" ? value.number().rounded(.towardZero) : value.number()) : .number(0)
                    return (converted, nil)
                }
                result = try parse(env: &env, active: active)
                try expect(")")
            case "{":
                let items = try list(ending: "}", env: &env, active: active)
                if active {
                    var size = 1
                    for item in items {
                        size += try item.arraySize()
                        try requireEQ(size <= maximumSize, "expression array exceeds the size limit")
                    }
                }
                result = (.array(items), nil)
            case "+", "-", "not":
                let value = try eval(env: &env, active: active, minimum: 13)
                let applied: Value = if !active { .number(0) }
                    else if token == "not" { .bool(!value.boolValue) }
                    else { try EqualizerConfigExpression.finite(token == "-" ? -value.number() : value.number()) }
                return (applied, nil)
            case "true", "false": result = (.bool(token == "true"), nil)
            case "and", "or", "xor": throw EqualizerProblem("expected an expression")
            default:
                if token.first == "\"" {
                    result = (.string(String(token.dropFirst().dropLast().replacing(#/\\(["\\])/#) { String($0.1) })), nil)
                } else if let first = token.first, first.isLetter || first == "_" {
                    if consume("(") {
                        let args = try list(ending: ")", env: &env, active: active)
                        result = (active ? try EqualizerConfigExpression.call(token, args) : .number(0), nil)
                    } else { result = (.number(0), token) }
                } else if let number = Double(token) {
                    result = (.number(number), nil)
                } else { throw EqualizerProblem("expected an expression") }
            }
            while consume("[") {
                let container = try resolve(result, env: env, active: active)
                let index = try eval(env: &env, active: active)
                try expect("]")
                if active {
                    let position = try index.integer()
                    guard case .array(let items) = container else { throw EqualizerProblem("expected an array") }
                    try requireEQ(position >= 0 && position < items.count, "array index is out of range")
                    result = (items[Int(position)], nil)
                } else { result = (.number(0), nil) }
            }
            return result
        }
        private mutating func list(ending: String, env: inout EqualizerConfigExpression, active: Bool) throws -> [Value] {
            if consume(ending) { return [] }
            var values = [try eval(env: &env, active: active)]
            while consume(",") { values.append(try eval(env: &env, active: active)) }
            try expect(ending)
            return values
        }
        mutating func consume(_ symbol: String) -> Bool {
            guard tokens.first == symbol else { return false }
            tokens.removeFirst()
            return true
        }
        private mutating func expect(_ symbol: String) throws {
            guard consume(symbol) else { throw EqualizerProblem("expected \(symbol)") }
        }
    }
}
