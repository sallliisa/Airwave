import Foundation

nonisolated struct EqualizerStereoChannels: OptionSet, Equatable {
    let rawValue: UInt8
    static let left = Self(rawValue: 1), right = Self(rawValue: 2)
    static let both: Self = [.left, .right]
}

extension EqualizerStereoChannels {
    init(_ spelling: Substring) throws {
        switch spelling.uppercased() {
        case "L", "1": self = .left
        case "R", "2": self = .right
        default: throw EqualizerProblem("Channel '\(spelling)' is unavailable in stereo. Use L, R, 1, or 2.")
        }
    }
}

nonisolated enum EqualizerDelay: Equatable {
    case milliseconds(Double)
    case samples(Double)
    func frames(at sampleRate: Double) -> Double {
        switch self {
        case .milliseconds(let value): (sampleRate * value / 1_000).rounded()
        case .samples(let value): value.rounded()
        }
    }
}

nonisolated struct EqualizerCopyAssignment: Equatable {
    let target: EqualizerStereoChannels
    private var leftFactor = 0.0, rightFactor = 0.0
    private var constant = 0.0
    init(_ assignment: Substring) throws {
        let invalid = EqualizerProblem.invalidCopy
        let fields = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == 2, !fields[0].isEmpty, !fields[1].isEmpty else { throw invalid }
        target = try EqualizerStereoChannels(fields[0])
        let terms = fields[1].split(separator: "+", maxSplits: 64, omittingEmptySubsequences: false)
        guard terms.count <= 64 else { throw invalid }
        for term in terms {
            guard !term.isEmpty else { throw invalid }
            let factor: Float, channel: Substring
            if let star = term.firstIndex(of: "*") {
                channel = term[term.index(after: star)...]
                let scale = term[..<star], decibels = scale.lowercased().hasSuffix("db")
                guard !channel.isEmpty, let value = Double(decibels ? scale.dropLast(2) : scale), value.isFinite else {
                    throw invalid
                }
                factor = Float(decibels ? pow(10, value / 20) : value)
                guard factor.isFinite else { throw invalid }
            } else if term == "0" || term.contains(".") {
                guard let value = Float(term), value.isFinite else { throw invalid }
                constant += Double(value)
                continue
            } else {
                channel = term
                factor = 1
            }
            if try EqualizerStereoChannels(channel) == .left { leftFactor += Double(factor) }
            else { rightFactor += Double(factor) }
        }
    }

    func sample(left: Float, right: Float) -> Float {
        let value = Float(leftFactor * Double(left) + rightFactor * Double(right) + constant)
        return value.isFinite ? value : 0
    }
}

private extension EqualizerProblem {
    static let invalidCopy = Self("Copy requires assignments such as L=L+0.5*R or R=0.0.")
    static let invalidDelay = Self("Delay requires a nonnegative number followed by ms or samples.")
}

nonisolated enum EqualizerStereoCommand: Equatable {
    static let maximumCopyAssignments = 64
    case channel(EqualizerStereoChannels)
    case copy([EqualizerCopyAssignment])
    case delay(EqualizerDelay)
    static func parse(command: String, parameters: String) throws -> Self? {
        switch command.lowercased() {
        case "channel":
            let channels = parameters.split(whereSeparator: \.isWhitespace)
            try requireEQ(!channels.isEmpty, "Channel requires a stereo channel or all.")
            var selection: EqualizerStereoChannels = []
            for channel in channels {
                if channel.lowercased() == "all" {
                    selection = .both
                } else { selection.insert(try EqualizerStereoChannels(channel)) }
            }
            return .channel(selection)
        case "copy":
            let assignments = parameters.split(maxSplits: maximumCopyAssignments, whereSeparator: \.isWhitespace)
            guard !assignments.isEmpty, assignments.count <= maximumCopyAssignments else { throw EqualizerProblem.invalidCopy }
            return .copy(try assignments.map(EqualizerCopyAssignment.init))
        case "delay": return .delay(try parseDelay(parameters))
        default: return nil
        }
    }

    private static func parseDelay(_ parameters: String) throws -> EqualizerDelay {
        let value = parameters.trimmingCharacters(in: .whitespaces).lowercased()
        guard let unit = ["ms", "samples"].first(where: { value.hasSuffix($0) }) else { throw EqualizerProblem.invalidDelay }
        let number = value.dropLast(unit.count).trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        guard let delay = Double(number), delay.isFinite, delay >= 0 else { throw EqualizerProblem.invalidDelay }
        return unit == "ms" ? .milliseconds(delay) : .samples(delay)
    }
}

nonisolated struct EqualizerStereoCopy {
    private let leftMix, rightMix: EqualizerCopyAssignment?
    init(assignments: [EqualizerCopyAssignment]) {
        leftMix = assignments.last(where: { $0.target == .left })
        rightMix = assignments.last(where: { $0.target == .right })
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        for frame in 0..<frameCount {
            let leftInput = left[frame], rightInput = right[frame]
            if let leftMix { left[frame] = leftMix.sample(left: leftInput, right: rightInput) }
            if let rightMix { right[frame] = rightMix.sample(left: leftInput, right: rightInput) }
        }
    }
}

nonisolated final class EqualizerStereoDelay {
    static let maximumSampleCount = 1_920_000
    let sampleCount: Int
    private let history: UnsafeMutablePointer<Float>
    private let left, right: UnsafeMutablePointer<Float>?
    private let historyCount: Int
    private var position = 0
    init(delay: EqualizerDelay, sampleRate: Double, channels: EqualizerStereoChannels) throws {
        let rounded = delay.frames(at: sampleRate)
        guard rounded >= 0 else { throw EqualizerProblem.invalidDelay }
        let limit = min(sampleRate * 10, Double(Self.maximumSampleCount))
        try requireEQ(rounded <= limit, "Delay exceeds Airwave's 10-second or 1,920,000-sample limit.")
        sampleCount = Int(rounded)
        historyCount = channels == .both ? sampleCount * 2 : sampleCount
        history = .allocate(capacity: historyCount)
        history.initialize(repeating: 0, count: historyCount)
        left = channels.contains(.left) ? history : nil
        right = channels.contains(.right) ? history + (historyCount - sampleCount) : nil
    }
    deinit { history.deallocate() }
    func reset() {
        position = 0
        history.update(repeating: 0, count: historyCount)
    }

    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard sampleCount > 0 else { return }
        for frame in 0..<frameCount {
            if let history = self.left { swap(&left[frame], &history[position]) }
            if let history = self.right { swap(&right[frame], &history[position]) }
            position += 1
            if position == sampleCount { position = 0 }
        }
    }
}
