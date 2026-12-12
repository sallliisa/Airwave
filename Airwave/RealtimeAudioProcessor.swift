import Accelerate

/// Fixed-storage frame adapter for the audio render thread.
///
/// Capture width (inputChannelCount) follows the tapped device stream. Paired
/// renderers convolve their channels; unpaired channels fold into the stereo
/// mix through equal-power downmix gains. Output stays stereo.
nonisolated final class RealtimeAudioProcessor {
    let blockSize: Int
    let maxFramesPerCallback: Int
    let inputChannelCount: Int

    private let renderers: [VirtualSpeakerRenderer]
    /// Speaker identity of every captured channel, used to fold down channels
    /// without a paired convolution renderer.
    private let fallbackSpeakers: [VirtualSpeaker]
    private let pendingInputs: [UnsafeMutablePointer<Float>]
    private let blockLeft: UnsafeMutablePointer<Float>
    private let blockRight: UnsafeMutablePointer<Float>
    private let tempLeft: UnsafeMutablePointer<Float>
    private let tempRight: UnsafeMutablePointer<Float>
    private let fifoLeft: UnsafeMutablePointer<Float>
    private let fifoRight: UnsafeMutablePointer<Float>
    private let fifoCapacity: Int
    private let fixedLatency: Bool

    private var pendingCount = 0
    private var fifoReadIndex = 0
    private var fifoCount = 0
    private var hasProducedBlock = false
    private var primingRemaining = 0
    private var hasArmedCushion = false
    private var silenceEmitted = 0

    init(
        renderers: [VirtualSpeakerRenderer],
        inputChannelCount: Int,
        fallbackSpeakers: [VirtualSpeaker],
        blockSize: Int = 512,
        maxFramesPerCallback: Int = 4096,
        fixedLatency: Bool = false
    ) {
        precondition(blockSize > 0)
        precondition(maxFramesPerCallback > 0)
        precondition((1...16).contains(inputChannelCount))
        precondition(renderers.count <= max(2, inputChannelCount))
        precondition(fallbackSpeakers.count == inputChannelCount)

        self.renderers = renderers
        self.inputChannelCount = inputChannelCount
        self.fallbackSpeakers = fallbackSpeakers
        self.blockSize = blockSize
        self.maxFramesPerCallback = maxFramesPerCallback
        self.fifoCapacity = maxFramesPerCallback + blockSize
        self.fixedLatency = fixedLatency

        pendingInputs = (0..<inputChannelCount).map { _ in
            UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        }
        blockLeft = .allocate(capacity: blockSize)
        blockRight = .allocate(capacity: blockSize)
        fifoLeft = .allocate(capacity: fifoCapacity)
        fifoRight = .allocate(capacity: fifoCapacity)
        tempLeft = .allocate(capacity: blockSize)
        tempRight = .allocate(capacity: blockSize)
        resetStorage()
    }

    deinit {
        for pointer in pendingInputs { pointer.deallocate() }
        blockLeft.deallocate()
        blockRight.deallocate()
        fifoLeft.deallocate()
        fifoRight.deallocate()
        tempLeft.deallocate()
        tempRight.deallocate()
    }

    /// Process any positive callback size up to maxFramesPerCallback.
    /// Underflow is deliberate: newly buffered samples produce silence until a full DSP block exists.
    /// A nil channel pointer contributes silence rather than aliasing another channel.
    /// `inputOffset` is the frame position within every source channel buffer,
    /// so callers can hand segment views without copying.
    func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        inputOffset: Int,
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(frameCount <= maxFramesPerCallback)
        precondition(inputChannelCount == self.inputChannelCount)

        var segmentOffset = 0
        while segmentOffset < frameCount {
            let copyCount = min(blockSize - pendingCount, frameCount - segmentOffset)
            for channel in 0..<self.inputChannelCount {
                let destination = pendingInputs[channel].advanced(by: pendingCount)
                if let source = inputChannels[channel] {
                    destination.update(from: source + inputOffset + segmentOffset, count: copyCount)
                } else {
                    memset(destination, 0, copyCount * MemoryLayout<Float>.size)
                }
            }

            pendingCount += copyCount
            segmentOffset += copyCount

            if pendingCount == blockSize {
                processPendingBlock()
                pendingCount = 0
            }
        }

        drain(leftOutput: leftOutput, rightOutput: rightOutput, frameCount: frameCount)
    }

    func reset() {
        for renderer in renderers {
            renderer.convolver.reset()
        }
        resetStorage()
    }

    private func resetStorage() {
        // Pending input and the mix buffers are fully overwritten before each use.
        if fixedLatency {
            memset(fifoLeft, 0, blockSize * MemoryLayout<Float>.size)
            memset(fifoRight, 0, blockSize * MemoryLayout<Float>.size)
        }
        pendingCount = 0
        fifoReadIndex = 0
        fifoCount = fixedLatency ? blockSize : 0
        hasProducedBlock = false
        primingRemaining = 0
        hasArmedCushion = false
        silenceEmitted = 0
    }

    private func processPendingBlock() {
        memset(blockLeft, 0, blockSize * MemoryLayout<Float>.size)
        memset(blockRight, 0, blockSize * MemoryLayout<Float>.size)

        // Both mono renderers can read the same unmodified input block.
        for index in renderers.indices {
            let input = pendingInputs[inputChannelCount == 1 ? 0 : index]
            renderers[index].convolver.process(input: input, outputLeft: tempLeft, outputRight: tempRight)
            vDSP_vadd(blockLeft, 1, tempLeft, 1, blockLeft, 1, vDSP_Length(blockSize))
            vDSP_vadd(blockRight, 1, tempRight, 1, blockRight, 1, vDSP_Length(blockSize))
        }
        if renderers.count < inputChannelCount {
            for channel in renderers.count..<inputChannelCount { foldDown(channel: channel) }
        }

        // At most two segments: up to the end of the ring, then the wrap.
        let writeIndex = (fifoReadIndex + fifoCount) % fifoCapacity
        let firstCount = min(blockSize, fifoCapacity - writeIndex)
        (fifoLeft + writeIndex).update(from: blockLeft, count: firstCount)
        (fifoRight + writeIndex).update(from: blockRight, count: firstCount)
        if firstCount < blockSize {
            fifoLeft.update(from: blockLeft + firstCount, count: blockSize - firstCount)
            fifoRight.update(from: blockRight + firstCount, count: blockSize - firstCount)
        }
        fifoCount += blockSize
        hasProducedBlock = true
        precondition(fifoCount <= fifoCapacity)
    }

    private func foldDown(channel: Int) {
        let gains = StereoDownmixGains.gains(for: fallbackSpeakers[channel])
        var leftGain = gains.left
        var rightGain = gains.right
        let input = pendingInputs[channel]
        if leftGain != 0 {
            vDSP_vsma(input, 1, &leftGain, blockLeft, 1, blockLeft, 1, vDSP_Length(blockSize))
        }
        if rightGain != 0 {
            vDSP_vsma(input, 1, &rightGain, blockRight, 1, blockRight, 1, vDSP_Length(blockSize))
        }
    }

    private func drain(
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        var outputOffset = 0
        if primingRemaining > 0 {
            let cushion = min(primingRemaining, frameCount)
            memset(leftOutput, 0, cushion * MemoryLayout<Float>.size)
            memset(rightOutput, 0, cushion * MemoryLayout<Float>.size)
            primingRemaining -= cushion
            silenceEmitted += cushion
            outputOffset = cushion
        }

        let requested = frameCount - outputOffset
        let available = min(fifoCount, requested)
        if available > 0 {
            let firstCount = min(available, fifoCapacity - fifoReadIndex)
            let left = leftOutput + outputOffset
            let right = rightOutput + outputOffset
            left.update(from: fifoLeft + fifoReadIndex, count: firstCount)
            right.update(from: fifoRight + fifoReadIndex, count: firstCount)
            if firstCount < available {
                (left + firstCount).update(from: fifoLeft, count: available - firstCount)
                (right + firstCount).update(from: fifoRight, count: available - firstCount)
            }
            fifoReadIndex = (fifoReadIndex + available) % fifoCapacity
            fifoCount -= available
        }

        // Underflow is deliberate: silence until a full DSP block exists.
        if available < requested {
            let missing = requested - available
            memset(leftOutput.advanced(by: outputOffset + available), 0, missing * MemoryLayout<Float>.size)
            memset(rightOutput.advanced(by: outputOffset + available), 0, missing * MemoryLayout<Float>.size)
            silenceEmitted += missing
            if hasProducedBlock && !hasArmedCushion {
                hasArmedCushion = true
                primingRemaining = max(0, blockSize - silenceEmitted)
            }
        }
    }
}
