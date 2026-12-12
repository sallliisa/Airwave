import Foundation

nonisolated struct EqualizerConfigExpression {
    enum Value: Equatable {
        case number(Double), bool(Bool), string(String), array([Value])
        var boolValue: Bool {
            switch self {
            case let .number(value): return value != 0
            case let .bool(value): return value
            case let .string(value): return !value.isEmpty && value != "false" && value != "0"
            case let .array(items): return !items.isEmpty
            }
        }
        var rendered: String {
            switch self {
            case let .number(value):
                if let integer = Int64(exactly: value) { return String(integer) }
                return String(value)
            case let .bool(value): return String(value)
            case let .string(value): return value
            case let .array(items): return "{" + items.map(\.rendered).joined(separator: ",") + "}"
            }
        }
        fileprivate var size: Int {
            switch self {
            case let .string(value): return value.utf8.count + 1
            case let .array(items): return 1 + items.reduce(0) { $0 + $1.size }
            default: return 1
            }
        }
        fileprivate var depth: Int {
            guard case let .array(items) = self else { return 0 }
            return 1 + (items.map(\.depth).max() ?? 0)
        }
        fileprivate func number() throws -> Double {
            guard case let .number(value) = self else { throw EqualizerProblem("expected a number") }
            return value
        }
        fileprivate func string() throws -> String {
            guard case let .string(value) = self else { throw EqualizerProblem("expected a string") }
            return value
        }
        fileprivate func integer() throws -> Int64 {
            let value = try number()
            guard let integer = Int64(exactly: value) else { throw EqualizerProblem("expected an integer") }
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
    mutating func evaluate(_ source: String) throws -> Value { try Self.parse(source) { try run($0) } }
    static func validateSyntax(_ source: String) throws { try parse(source) { _ in } }
    private static func parse<T>(_ source: String, perform: (Expression) throws -> T) throws -> T {
        var parser = try Parser(source)
        var result = try perform(parser.parse())
        while parser.consume(";"), !parser.tokens.isEmpty { result = try perform(parser.parse()) }
        try requireEQ(parser.tokens.isEmpty, "unexpected token in expression")
        return result
    }

    mutating func expandInline(_ argument: String) throws -> String {
        guard argument.contains("`") else { return argument }
        var text = argument[...], part = "", output = ""
        var inline = false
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
        output += part
        return output
    }

    private mutating func run(_ expression: Expression) throws -> Value {
        switch expression {
        case let .literal(value): return value
        case let .variable(name): return try value(for: name)
        case let .unary(op, operand):
            let value = try run(operand)
            switch op {
            case "-": return try Self.finite(-value.number())
            case "+", "float": return try Self.finite(value.number())
            case "int": return try Self.finite(value.number().rounded(.towardZero))
            default: return .bool(!value.boolValue)
            }
        case let .binary(op, lhs, rhs):
            let left = try run(lhs)
            if op == "and" && !left.boolValue { return .bool(false) }
            if op == "or" && left.boolValue { return .bool(true) }
            return try Self.apply(op, left, run(rhs))
        case let .assignment(op, name, expression):
            try requireEQ(constants[name] == nil, "cannot assign to \(name)")
            try requireEQ(variables[name] != nil || variables.count < 128, "expression has too many variables")
            let assigned = try run(expression)
            let result = op == "=" ? assigned : try Self.apply(String(op.dropLast()), value(for: name), assigned)
            variables[name] = result
            return result
        case let .conditional(predicate, yes, no): return try run(run(predicate).boolValue ? yes : no)
        case let .call(name, arguments):
            if name == "readRegString" || name == "readRegDWORD" {
                throw EqualizerProblem("\(name) requires the Windows registry")
            }
            let values = try arguments.map { try run($0) }
            return try Self.call(name, values)
        case let .array(items):
            var values: [Value] = [], size = 1
            for item in items {
                let value = try run(item)
                size += value.size
                try requireEQ(size <= Self.maximumSize && value.depth < 32, "expression array exceeds the size limit")
                values.append(value)
            }
            return .array(values)
        case let .element(array, index):
            let value = try run(array), position = try run(index).integer()
            guard case let .array(items) = value else { throw EqualizerProblem("expected an array") }
            try requireEQ(position >= 0 && position < items.count, "array index is out of range")
            return items[Int(position)]
        }
    }

    private func value(for name: String) throws -> Value {
        guard let value = variables[name] ?? constants[name] else { throw EqualizerProblem("unknown variable \(name)") }
        return value
    }

    private static func apply(_ op: String, _ lhs: Value, _ rhs: Value) throws -> Value {
        switch op {
        case "and": return .bool(lhs.boolValue && rhs.boolValue)
        case "or": return .bool(lhs.boolValue || rhs.boolValue)
        case "xor": return .bool(lhs.boolValue != rhs.boolValue)
        case "==": return .bool(lhs == rhs)
        case "!=": return .bool(lhs != rhs)
        case "<", ">", "<=", ">=":
            if case let .string(left) = lhs, case let .string(right) = rhs { return .bool(compare(op, left, right)) }
            return try .bool(compare(op, lhs.number(), rhs.number()))
        case "+":
            switch (lhs, rhs) {
            case (.string, _), (_, .string): return try checkedString(lhs.rendered + rhs.rendered)
            default: return try finite(lhs.number() + rhs.number())
            }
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
        case "<": return lhs < rhs
        case ">": return lhs > rhs
        case "<=": return lhs <= rhs
        default: return lhs >= rhs
        }
    }

    private static func checkedString(_ text: String) throws -> Value {
        try requireEQ(text.utf8.count <= maximumSize, "expression string exceeds the size limit")
        return .string(text)
    }

    private static let math: [String: @Sendable (Double) -> Double] = [
        "abs": { abs($0) }, "sin": { sin($0) }, "cos": { cos($0) }, "tan": { tan($0) },
        "sinh": { sinh($0) }, "cosh": { cosh($0) }, "tanh": { tanh($0) },
        "ln": { log($0) }, "log": { log($0) }, "log10": { log10($0) }, "exp": { exp($0) }, "sqrt": { sqrt($0) }]
    private static func call(_ name: String, _ arguments: [Value]) throws -> Value {
        if let function = math[name] {
            try requireEQ(arguments.count == 1, "\(name) expects one argument")
            return try finite(function(arguments[0].number()))
        }
        switch name {
        case "min", "max", "sum":
            guard let first = arguments.first else { throw EqualizerProblem("\(name) expects at least one argument") }
            let values: [Value]
            if arguments.count == 1, case let .array(items) = first { values = items }
            else { values = arguments }
            let numbers = try values.map { try $0.number() }
            guard let first = numbers.first else { throw EqualizerProblem("\(name) expects at least one number") }
            switch name {
            case "min": return .number(numbers.min() ?? first)
            case "max": return .number(numbers.max() ?? first)
            default: return try finite(numbers.reduce(0, +))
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
            default:
                let text = name == "tolower" ? value.lowercased() : value.uppercased()
                return try checkedString(text)
            }
        case "sizeof":
            guard arguments.count == 1, case let .array(items) = arguments[0] else {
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
        var matches: [NSTextCheckingResult] = [], progress = 0
        var stopped = false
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
            var values: [Value] = [], size = 0
            for index in 0..<match.numberOfRanges {
                let range = match.range(at: index)
                let capture = range.location == NSNotFound ? "" : source.substring(with: range)
                size += capture.utf8.count + 1
                try requireEQ(size <= maximumSize, "regular expression result exceeds the size limit")
                values.append(.string(capture))
            }
            return .array(values)
        }
        var result = "", previousEnd = 0
        for match in matches {
            result += source.substring(with: NSRange(location: previousEnd, length: match.range.location - previousEnd))
            result += regex.replacementString(for: match, in: input, offset: 0, template: template)
            previousEnd = NSMaxRange(match.range)
            try requireEQ(result.utf8.count <= maximumSize, "regular expression result exceeds the size limit")
        }
        result += source.substring(from: previousEnd)
        return try checkedString(result)
    }

    private static func finite(_ value: Double) throws -> Value {
        try requireEQ(value.isFinite, "expression result is not finite")
        return .number(value)
    }

    private indirect enum Expression {
        case literal(Value), variable(String), unary(String, Expression), binary(String, Expression, Expression)
        case assignment(String, String, Expression), conditional(Expression, Expression, Expression)
        case call(String, [Expression]), array([Expression]), element(Expression, Expression)
    }

    private struct Parser {
        private static let precedence = [
            "=": 1, "+=": 1, "-=": 1, "*=": 1, "/=": 1,
            "or": 3, "xor": 4, "and": 5, "|": 6, "&": 7,
            "==": 8, "!=": 8, "<": 9, ">": 9, "<=": 9, ">=": 9,
            "<<": 10, ">>": 10, "+": 11, "-": 11, "*": 12, "/": 12, "^": 13
        ]
        var tokens: ArraySlice<Substring>
        init(_ source: String) throws {
            try requireEQ(source.utf8.count <= maximumSize, "expression exceeds the size limit")
            var rest = source[...], result: [Substring] = []
            let number = #/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]*)(?:[eE][+-]?[0-9]*)?/#, quoted = #/"(?:[^"\\]|\\.)*"/#
            while let char = rest.first {
                if char.isWhitespace {
                    rest.removeFirst()
                    continue
                }
                try requireEQ(result.count < 512, "expression has too many tokens")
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
                result.append(token)
                rest = rest[token.endIndex...]
            }
            tokens = result[...]
        }
        mutating func parse(minimum: Int = 1) throws -> Expression {
            var lhs = try primary()
            while let op = tokens.first.map(String.init) {
                if op == "?", minimum <= 2 {
                    tokens.removeFirst()
                    let yes = try parse()
                    try expect(":")
                    lhs = try .conditional(lhs, yes, parse(minimum: 2))
                    continue
                }
                guard let priority = Self.precedence[op], priority >= minimum else { break }
                tokens.removeFirst()
                if priority == 1 {
                    guard case let .variable(name) = lhs else { throw EqualizerProblem("expected an assignment variable") }
                    lhs = try .assignment(op, name, parse(minimum: priority))
                } else { lhs = try .binary(op, lhs, parse(minimum: op == "^" ? priority : priority + 1)) }
            }
            return lhs
        }
        private mutating func primary() throws -> Expression {
            guard let token = tokens.popFirst() else { throw EqualizerProblem("expected an expression") }
            var result: Expression
            switch token {
            case "(":
                if let type = tokens.first, type == "int" || type == "float", tokens.dropFirst().first == ")" {
                    tokens.removeFirst(2)
                    return try .unary(String(type), parse(minimum: 13))
                }
                result = try parse()
                try expect(")")
            case "{": result = try .array(list(ending: "}"))
            case "+", "-", "not": return try .unary(String(token), parse(minimum: 13))
            case "true", "false": result = .literal(.bool(token == "true"))
            case "and", "or", "xor": throw EqualizerProblem("expected an expression")
            default:
                if token.first == "\"" {
                    let value = token.dropFirst().dropLast().replacing(#/\\(["\\])/#) { String($0.1) }
                    result = .literal(.string(String(value)))
                } else if let first = token.first, first.isLetter || first == "_" {
                    result = try consume("(") ? .call(String(token), list(ending: ")")) : .variable(String(token))
                } else if let number = Double(token) {
                    result = .literal(.number(number))
                } else { throw EqualizerProblem("expected an expression") }
            }
            while consume("[") {
                result = try .element(result, parse())
                try expect("]")
            }
            return result
        }
        private mutating func list(ending: String) throws -> [Expression] {
            if consume(ending) { return [] }
            var values = [try parse()]
            while consume(",") { values.append(try parse()) }
            try expect(ending)
            return values
        }
        mutating func consume(_ symbol: String) -> Bool {
            guard let first = tokens.first, first == symbol else { return false }
            tokens.removeFirst()
            return true
        }
        private mutating func expect(_ symbol: String) throws {
            guard consume(symbol) else { throw EqualizerProblem("expected \(symbol)") }
        }
    }
}
