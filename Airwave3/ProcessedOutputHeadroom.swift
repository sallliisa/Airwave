nonisolated struct ProcessedOutputHeadroom {
    private var rate: Double?
    private var gain: Float = 1

    mutating func apply(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
                        frames: Int, sampleRate: Double?) {
        if rate != sampleRate {
            gain = 1
            rate = sampleRate
        }
        guard let sampleRate, frames > 0 else { return }

        var peak: Float = 0
        for frame in 0..<frames {
            if left[frame].isFinite { peak = max(peak, abs(left[frame])) }
            if right[frame].isFinite { peak = max(peak, abs(right[frame])) }
        }

        // Attenuate the entire block immediately and recover over 100 ms.
        let ceiling: Float = 0.98
        let safeGain = peak > ceiling ? ceiling.nextDown / peak : 1
        let start = min(gain, safeGain)
        gain = min(safeGain, gain + Float(1 / (sampleRate * 0.1)) * Float(frames))
        guard start != 1 else { return }
        let step = (gain - start) / Float(frames)
        for frame in 0..<frames {
            let level = min(gain, start + step * Float(frame))
            left[frame] *= level
            right[frame] *= level
        }
    }
}
