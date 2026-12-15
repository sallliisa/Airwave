import Foundation

extension EqualizerFilter {
    // The parser validates the filter parameters. Only the host rate and derived values remain.
    func biquad(at sampleRate: Double) throws -> [Double] {
        let amplitude = pow(10, gainDB / 40), center = try centerFrequency(amplitude)
        try requireEQ(center > 0 && center < sampleRate / 2, "Frequency must be finite, positive, and below Nyquist.")
        let omega = 2 * Double.pi * center / sampleRate, sine = sin(omega)
        let cosine = cos(omega)
        let alpha: Double
        switch shape {
        case .q(let q, _): alpha = sine / (2 * q)
        case .bandwidthOctaves(let bandwidth): alpha = sine * sinh(log(2) * bandwidth * omega / (2 * sine))
        case .shelfSlope(let slope, _):
            let damping = (amplitude + 1 / amplitude) * (1 / slope - 1) + 2
            guard damping.isFinite, damping > 0 else { throw Self.invalidSlope }
            alpha = sine / 2 * sqrt(damping)
        }
        let middle = -2 * cosine
        func normalized(_ b0: Double, _ b1: Double, _ b2: Double,
                        _ a0: Double, _ a1: Double, _ a2: Double) throws -> [Double] {
            let section = [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
            try requireEQ(a0.isFinite && section.allSatisfy(\.isFinite), "Filter coefficients must be finite.")
            return section
        }
        switch type {
        case .lowPass, .highPass:
            let sign = type == .lowPass ? 1.0 : -1.0, b0 = (1 - sign * cosine) / 2
            return try normalized(b0, sign * 2 * b0, b0, 1 + alpha, middle, 1 - alpha)
        case .bandPass: return try normalized(alpha, 0, -alpha, 1 + alpha, middle, 1 - alpha)
        case .notch: return try normalized(1, middle, 1, 1 + alpha, middle, 1 - alpha)
        case .allPass: return try normalized(1 - alpha, middle, 1 + alpha, 1 + alpha, middle, 1 - alpha)
        case .peaking:
            return try normalized(1 + alpha * amplitude, middle, 1 - alpha * amplitude,
                                  1 + alpha / amplitude, middle, 1 - alpha / amplitude)
        case .lowShelf, .highShelf:
            let sign = type == .lowShelf ? 1.0 : -1.0, beta = 2 * sqrt(amplitude) * alpha
            let sum = amplitude + 1, difference = sign * (amplitude - 1)
            let b = sum - difference * cosine, a = sum + difference * cosine
            return try normalized(amplitude * (b + beta), 2 * amplitude * (difference - sum * cosine),
                                  amplitude * (b - beta), a + beta, -2 * (difference + sum * cosine), a - beta)
        }
    }

    private static let invalidSlope = EqualizerProblem("Shelf slope must produce a finite, positive damping coefficient.")
    private func centerFrequency(_ amplitude: Double) throws -> Double {
        let slope: Double
        switch shape {
        case .q(let q, frequency: .corner): slope = 1 / ((1 / (q * q) - 2) / (amplitude + 1 / amplitude) + 1)
        case .shelfSlope(let value, frequency: .corner): slope = value
        default: return frequencyHz
        }
        guard slope.isFinite, slope > 0 else { throw Self.invalidSlope }
        // Equalizer APO adjusts DCX2496 shelf corners to the biquad's center frequency.
        let factor = pow(10, abs(gainDB) / (80 * slope))
        return type == .lowShelf ? frequencyHz * factor : frequencyHz / factor
    }
}
