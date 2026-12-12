import Accelerate
import os

private extension DSPSplitComplex {
    func offset(_ bins: Int) -> Self { Self(realp: realp + bins, imagp: imagp + bins) }
}

nonisolated final class StereoConvolutionEngine {
    private static let setups = OSAllocatedUnfairLock(uncheckedState: [vDSP_Length: FFTSetup]())
    private let fftSetup: FFTSetup
    private let log2n: vDSP_Length
    private let blockSize: Int
    private let partitionCount: Int
    private let inputBuffer: UnsafeMutablePointer<Float>
    private let history, left, right, leftTail, rightTail, accumulator: DSPSplitComplex
    private var position = 0
    private var fdlIndex = 0
    private var rightTailReady = false

    init?(leftEarHRIR: [Float], rightEarHRIR: [Float], blockSize: Int) {
        let taps = max(leftEarHRIR.count, rightEarHRIR.count)
        guard taps > 0, blockSize > 0, blockSize.nonzeroBitCount == 1 else { return nil }
        let power = vDSP_Length(blockSize.trailingZeroBitCount + 1)
        guard let setup = Self.setups.withLockUnchecked({ cache in
            if cache[power] == nil { cache[power] = vDSP_create_fftsetup(power, FFTRadix(kFFTRadix2)) }
            return cache[power]
        }) else { return nil }
        fftSetup = setup
        log2n = power
        self.blockSize = blockSize
        partitionCount = (taps + blockSize - 1) / blockSize

        // One overlap-save buffer, three scratch spectra and three banks of partitions.
        let bins = partitionCount * blockSize
        let count = 8 * blockSize + 6 * bins
        inputBuffer = .allocate(capacity: count)
        inputBuffer.initialize(repeating: 0, count: count)
        var cursor = inputBuffer + 2 * blockSize
        func spectrum(_ size: Int) -> DSPSplitComplex {
            defer { cursor += 2 * size }
            return DSPSplitComplex(realp: cursor, imagp: cursor + size)
        }
        accumulator = spectrum(blockSize)
        leftTail = spectrum(blockSize)
        rightTail = spectrum(blockSize)
        history = spectrum(bins)
        left = spectrum(bins)
        right = spectrum(bins)
        partition(leftEarHRIR, into: left)
        partition(rightEarHRIR, into: right)
    }

    deinit { inputBuffer.deallocate() }

    private func partition(_ response: [Float], into filter: DSPSplitComplex) {
        response.withUnsafeBufferPointer { samples in
            for start in stride(from: 0, to: samples.count, by: blockSize) {
                let count = min(samples.count - start, blockSize)
                inputBuffer.update(from: samples.baseAddress! + start, count: count)
                (inputBuffer + count).update(repeating: 0, count: blockSize - count)
                let split = filter.offset(start)
                transform(inputBuffer, into: split)
                var scale = 0.125 / Float(blockSize)
                vDSP_vsmul(split.realp, 1, &scale, split.realp, 1, vDSP_Length(blockSize))
                vDSP_vsmul(split.imagp, 1, &scale, split.imagp, 1, vDSP_Length(blockSize))
            }
        }
        inputBuffer.update(repeating: 0, count: blockSize)
    }

    // BEGIN REALTIME CALLBACK
    private func transform(_ samples: UnsafePointer<Float>, into destination: DSPSplitComplex) {
        var split = destination
        samples.withMemoryRebound(to: DSPComplex.self, capacity: blockSize) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(blockSize))
        }
        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
    }

    /// Emit the causal prefix immediately. A partial block stays in the newest
    /// FDL slot until complete; only its newly arrived samples need output.
    func process(input: UnsafePointer<Float>, outputLeft: UnsafeMutablePointer<Float>,
                 outputRight: UnsafeMutablePointer<Float>?, frames: Int) {
        var offset = 0
        while offset < frames {
            let n = min(blockSize - position, frames - offset)
            if position == 0 {
                if n < blockSize {
                    memset(inputBuffer + blockSize + n, 0, (blockSize - n) * MemoryLayout<Float>.stride)
                }
                rightTailReady = false
                fdlIndex = fdlIndex == 0 ? partitionCount - 1 : fdlIndex - 1
            }
            (inputBuffer + blockSize + position).update(from: input + offset, count: n)
            transform(inputBuffer, into: history.offset(fdlIndex * blockSize))
            renderEar(left, cache: leftTail, refreshTail: position == 0,
                      output: outputLeft + offset, frames: n)
            if let outputRight {
                renderEar(right, cache: rightTail,
                          refreshTail: !rightTailReady, output: outputRight + offset, frames: n)
                rightTailReady = true
            }
            position += n
            offset += n
            if position == blockSize {
                inputBuffer.update(from: inputBuffer + blockSize, count: blockSize)
                position = 0
            }
        }
    }

    private func renderEar(_ filter: DSPSplitComplex, cache: DSPSplitComplex, refreshTail: Bool,
                           output: UnsafeMutablePointer<Float>, frames: Int) {
        var sum = accumulator
        if frames == blockSize || partitionCount == 1 {
            accumulate(0..<partitionCount, filter, into: sum)
        } else {
            // Only the newest partition changes while a partial block fills.
            if refreshTail { accumulate(1..<partitionCount, filter, into: cache) }
            accumulate(0..<1, filter, into: sum, adding: cache)
        }
        vDSP_fft_zrip(fftSetup, &sum, 1, log2n, FFTDirection(kFFTDirection_Inverse))
        let start = blockSize + position
        let odd = start % 2
        if odd == 1 { output[0] = sum.imagp[start / 2] }
        let pairs = (frames - odd) / 2
        if pairs > 0 {
            var valid = sum.offset((start + odd) / 2)
            (output + odd).withMemoryRebound(to: DSPComplex.self, capacity: pairs) {
                vDSP_ztoc(&valid, 1, $0, 2, vDSP_Length(pairs))
            }
        }
        if (start + frames) % 2 == 1 { output[frames - 1] = sum.realp[(start + frames) / 2] }
    }

    private func accumulate(_ partitions: Range<Int>, _ filter: DSPSplitComplex,
                            into destination: DSPSplitComplex, adding base: DSPSplitComplex? = nil) {
        // DC and Nyquist share a bin, but their products are independent.
        var dc = base?.realp[0] ?? 0
        var nyquist = base?.imagp[0] ?? 0
        var sum = destination
        var index = fdlIndex + partitions.lowerBound
        for partition in partitions {
            if index == partitionCount { index = 0 }
            var signal = history.offset(index * blockSize)
            var response = filter.offset(partition * blockSize)
            dc += signal.realp[0] * response.realp[0]
            nyquist += signal.imagp[0] * response.imagp[0]
            if partition == partitions.lowerBound && base == nil {
                vDSP_zvmul(&signal, 1, &response, 1, &sum, 1, vDSP_Length(blockSize), 1)
            } else {
                var prior = base ?? sum
                vDSP_zvma(&signal, 1, &response, 1, &prior, 1, &sum, 1, vDSP_Length(blockSize))
            }
            index += 1
        }
        sum.realp[0] = dc
        sum.imagp[0] = nyquist
    }

    func reset() {
        inputBuffer.update(repeating: 0, count: 2 * blockSize)
        history.realp.update(repeating: 0, count: 2 * partitionCount * blockSize)
        position = 0
        rightTailReady = false
        fdlIndex = 0
    }
    // END REALTIME CALLBACK
}
