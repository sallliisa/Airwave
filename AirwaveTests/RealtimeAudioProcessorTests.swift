import XCTest
@testable import Airwave

private let blockSize = 512
private let maxFrames = 4096

private func impulseRenderer(_ speaker: VirtualSpeaker, gain: Float, right: Float? = nil) -> VirtualSpeakerRenderer {
    let engine = try! XCTUnwrap(StereoConvolutionEngine(leftEarHRIR: [gain], rightEarHRIR: [right ?? gain],
                                                        blockSize: blockSize))
    return VirtualSpeakerRenderer(speaker: speaker, convolver: engine)
}

private func makeTestProcessor(
    _ renderers: [VirtualSpeakerRenderer], speakers: [VirtualSpeaker] = [.FL, .FR], fixedLatency: Bool = false
) -> RealtimeAudioProcessor {
    RealtimeAudioProcessor(renderers: renderers, inputChannelCount: speakers.count, fallbackSpeakers: speakers,
                           blockSize: blockSize, maxFramesPerCallback: maxFrames, fixedLatency: fixedLatency)
}

private func makeRampProcessor() -> RealtimeAudioProcessor {
    makeTestProcessor([impulseRenderer(.FL, gain: 1), impulseRenderer(.FR, gain: 1)])
}

private func ramp(frame: inout Int, count: Int, divisor: Float = 1) -> [Float] {
    defer { frame += count }
    return (1...count).map { Float(frame + $0) / divisor }
}

typealias StereoSamples = (left: [Float], right: [Float])

func withStereoInputs(
    _ left: [Float], _ right: [Float]?,
    render: ([UnsafePointer<Float>?], UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>) -> Void
) -> StereoSamples {
    var outLeft = [Float](repeating: .nan, count: left.count)
    var outRight = [Float](repeating: .nan, count: left.count)
    left.withUnsafeBufferPointer { l in
        if let right {
            precondition(right.count == left.count)
            right.withUnsafeBufferPointer { r in render([l.baseAddress, r.baseAddress], &outLeft, &outRight) }
        } else {
            render([l.baseAddress, nil], &outLeft, &outRight)
        }
    }
    return (outLeft, outRight)
}

extension RealtimeAudioProcessor {
    func render(left: [Float], right: [Float]?) -> StereoSamples {
        withStereoInputs(left, right) { inputs, l, r in
            process(inputChannels: inputs, inputChannelCount: 2, inputOffset: 0,
                    leftOutput: l, rightOutput: r, frameCount: left.count)
        }
    }

    fileprivate func render(_ inputs: [UnsafePointer<Float>?], frames: Int, passes: Int = 1) -> StereoSamples {
        var left = [Float](repeating: .nan, count: frames)
        var right = [Float](repeating: .nan, count: frames)
        for _ in 0..<passes {
            process(inputChannels: inputs, inputChannelCount: inputs.count, inputOffset: 0,
                    leftOutput: &left, rightOutput: &right, frameCount: frames)
        }
        return (left, right)
    }
}

private extension SpatialRendererCrossfader {
    func render(_ samples: [Float], mono: Bool = false) -> StereoSamples {
        withStereoInputs(samples, mono ? nil : samples) { inputs, l, r in
            if !processIfNeeded(inputChannels: inputs, inputChannelCount: 2, leftOutput: l,
                                rightOutput: r, frameCount: samples.count) {
                l.update(from: inputs[0]!, count: samples.count)
                r.update(from: inputs[0]!, count: samples.count)
            }
        }
    }
}

final class RealtimeAudioProcessorTests: XCTestCase {

    private let surroundSpeakers: [VirtualSpeaker] = [.FL, .FR, .FC, .LFE, .BL, .BR, .SL, .SR]

    private func makeProcessor(
        rendererCount: Int = 2, speakers: [VirtualSpeaker] = [.FL, .FR], fixedLatency: Bool = false
    ) -> RealtimeAudioProcessor {
        let renderers = (0..<rendererCount).map { impulseRenderer($0 == 0 ? .FL : .FR, gain: Float($0 + 1)) }
        return makeTestProcessor(renderers, speakers: speakers, fixedLatency: fixedLatency)
    }

    private func process(
        _ processor: RealtimeAudioProcessor, size: Int, leftValue: Float = 1, rightValue: Float = 2,
        input: [Float]? = nil
    ) -> ([Float], [Float]) {
        let left = input ?? [Float](repeating: leftValue, count: size)
        let right = input ?? [Float](repeating: rightValue, count: size)
        return processor.render(left: left, right: right)
    }

    func testAllRequiredCallbackSizesWriteFiniteOutput() {
        for size in [1, 64, 128, 256, 511, 512, 513, 768, 1024, 4096] {
            let processor = makeProcessor()
            let (left, right) = process(processor, size: size)
            XCTAssertTrue(left.allSatisfy { $0.isFinite }, "left size \(size)")
            XCTAssertTrue(right.allSatisfy { $0.isFinite }, "right size \(size)")
        }
    }

    func testMixedCallbackSequencePreservesOrderAfterAdapterLatency() {
        let processor = makeProcessor(rendererCount: 1)
        var output: [Float] = []
        for size in [128, 128, 128, 128, 513, 768, 1024, 4096] {
            output.append(contentsOf: process(processor, size: size).0)
        }

        XCTAssertEqual(output.count, 6913)
        XCTAssertTrue(output.prefix(384).allSatisfy { $0 == 0 })
        XCTAssertTrue(output.dropFirst(384).allSatisfy { abs($0 - 1) < 0.0001 })
    }

    func testFixedLatencyDelaysBothEarsByOneBlockAcrossHostCallbackSizesAndReset() {
        let schedules = [[512, 512, 4096], [128, 513, 7, 97, 4096], [127, 383, 17, 64, 4096]]
        let processor = makeProcessor(rendererCount: 1, fixedLatency: true)

        for schedule in schedules {
            processor.reset()
            var left: [Float] = []
            var right: [Float] = []
            for size in schedule {
                let (outputLeft, outputRight) = process(processor, size: size, rightValue: 0)
                left += outputLeft
                right += outputRight
            }

            for ear in [left, right] {
                XCTAssertEqual(Array(ear.prefix(blockSize)), [Float](repeating: 0, count: blockSize))
                XCTAssertTrue(ear.dropFirst(blockSize).allSatisfy { abs($0 - 1) < 0.0001 }, "schedule \(schedule)")
            }
        }
    }

    func testResetClearsPendingInputAndQueuedOutput() {
        let processor = makeProcessor(rendererCount: 1)
        _ = process(processor, size: 512)
        processor.reset()
        let (left, right) = process(processor, size: 1)

        XCTAssertEqual(left, [0])
        XCTAssertEqual(right, [0])
    }

    func testUnderflowSilenceAndMonoDuplication() {
        // Two paired renderers so both captured channels are consumed; the
        // identical feeds must then emerge identically on both ears.
        let processor = makeProcessor()
        let (underflowLeft, underflowRight) = process(processor, size: 3, leftValue: 0.5, rightValue: 0.5)
        XCTAssertEqual(underflowLeft, [0, 0, 0])
        XCTAssertEqual(underflowRight, underflowLeft)
        let (left, right) = process(processor, size: 512, leftValue: 0.5, rightValue: 0.5)
        XCTAssertEqual(left, right)
    }

    func testFifoWrapsWithoutLosingOrDuplicatingSamples() {
        // Every other callback wraps the 4608-frame ring. Only channel 0 carries the ramp.
        let processor = makeRampProcessor()
        let size = 4096
        var frame = 0
        for _ in 0..<6 {
            let input = ramp(frame: &frame, count: size, divisor: 100_000)
            let silence = [Float](repeating: 0, count: size)
            let (left, right) = processor.render(left: input, right: silence)
            for index in 0..<size {
                XCTAssertEqual(left[index], input[index], accuracy: 1e-5)
                XCTAssertEqual(right[index], input[index], accuracy: 1e-5)
            }
        }
    }

    func testUnalignedCallbacksNeverReorderOrDuplicateSamplesAcrossWrap() {
        // Callbacks smaller than blockSize underflow by design, so the stream is
        // gapped; what must hold across the FIFO wrap is that the samples that do
        // come out are in input order, each at most once.
        let processor = makeProcessor(rendererCount: 1)
        let size = 300
        var output: [Float] = []
        var frame = 0
        for _ in 0..<40 {
            let chunk = ramp(frame: &frame, count: size, divisor: 100_000)
            output.append(contentsOf: process(processor, size: size, input: chunk).0)
        }

        let delivered = output.filter { $0 != 0 }
        XCTAssertGreaterThan(delivered.count, 40 * size * 3 / 4)
        XCTAssertEqual(delivered, delivered.sorted())
        XCTAssertEqual(Set(delivered).count, delivered.count)
        XCTAssertTrue(delivered.allSatisfy { $0 <= Float(frame) / 100_000 })
    }

    func testCanariesRemainUnchanged() {
        let processor = makeProcessor(rendererCount: 1)
        let size = 4096
        let canary: Float = 12345
        let inputStorage = [Float](repeating: 0, count: size + 2)
        var outputStorage = [Float](repeating: canary, count: size + 2)
        inputStorage.withUnsafeBufferPointer { input in
            outputStorage.withUnsafeMutableBufferPointer { output in
                let start = output.baseAddress! + 1
                processor.process(inputChannels: [input.baseAddress! + 1, nil], inputChannelCount: 2,
                                  inputOffset: 0, leftOutput: start, rightOutput: start, frameCount: size)
            }
        }

        XCTAssertEqual(inputStorage[0], 0)
        XCTAssertEqual(inputStorage[size + 1], 0)
        XCTAssertEqual(outputStorage[0], canary)
        XCTAssertEqual(outputStorage[size + 1], canary)
    }

    func testEightIndependentFeedsEachReachTheirPairedRenderer() {
        let processor = makeProcessor(rendererCount: 8, speakers: surroundSpeakers)

        func drainedMix(zeroedChannel: Int?) -> (left: [Float], right: [Float]) {
            let storage = (1...8).flatMap { repeatElement(Float($0), count: blockSize) }
            return storage.withUnsafeBufferPointer { samples in
                let inputs: [UnsafePointer<Float>?] = (0..<8).map { channel in
                    channel == zeroedChannel ? nil : samples.baseAddress! + channel * blockSize
                }
                return processor.render(inputs, frames: blockSize, passes: 2)
            }
        }

        // Single-tap engines with gain (index + 1): the drained block equals
        // sum((i+1)^2) when every feed participates...
        let full = drainedMix(zeroedChannel: nil)
        let fullSum: Float = (1...8).reduce(0) { $0 + Float($1 * $1) }
        XCTAssertEqual(full.left.first!, fullSum, accuracy: 1e-3)

        // ...and drops by exactly (k+1)^2 when channel k goes silent, proving
        // each feed reaches its own renderer and nothing else.
        for zeroed in [0, 3, 7] {
            let partial = drainedMix(zeroedChannel: zeroed)
            let expected = fullSum - Float((zeroed + 1) * (zeroed + 1))
            XCTAssertEqual(partial.left.first!, expected, accuracy: 1e-3, "zeroed \(zeroed)")
            XCTAssertEqual(partial.right.first!, expected, accuracy: 1e-3, "zeroed \(zeroed)")
        }
    }

    func testUnpairedChannelsFoldThroughDownmixGainsWithoutConvolution() {
        let renderers = (0..<2).map { _ in impulseRenderer(.FL, gain: 0) }
        func drainedMix(loudChannels: Set<Int>) -> (left: Float, right: Float) {
            let processor = makeTestProcessor(renderers, speakers: surroundSpeakers)
            let storage = (0..<8).flatMap { repeatElement(Float(loudChannels.contains($0) ? 1 : 0), count: blockSize) }
            return storage.withUnsafeBufferPointer { samples in
                let inputs: [UnsafePointer<Float>?] = (0..<8).map { samples.baseAddress! + $0 * blockSize }
                let output = processor.render(inputs, frames: blockSize, passes: 2)
                return (output.left[0], output.right[0])
            }
        }

        // Surround fold-down: FC 0.707 both ears, BL/SL 0.5 left, BR/SR 0.5 right.
        let surround = drainedMix(loudChannels: [2, 4, 5, 6, 7])
        XCTAssertEqual(surround.left, 0.707 + 0.5 + 0.5, accuracy: 1e-4)
        XCTAssertEqual(surround.right, 0.707 + 0.5 + 0.5, accuracy: 1e-4)

        // LFE alone is omitted from the fold-down entirely.
        let lfeOnly = drainedMix(loudChannels: [3])
        XCTAssertEqual(lfeOnly.left, 0, accuracy: 1e-6)
        XCTAssertEqual(lfeOnly.right, 0, accuracy: 1e-6)
    }

    func testMonoCaptureDuplicatesIntoBothRendererFeeds() {
        let processor = makeTestProcessor(
            [impulseRenderer(.FL, gain: 1, right: 0), impulseRenderer(.FR, gain: 0, right: 1)], speakers: [.FC])
        let feed = [Float](repeating: 1, count: blockSize)
        let (outputLeft, outputRight) = feed.withUnsafeBufferPointer {
            processor.render([$0.baseAddress], frames: blockSize, passes: 2)
        }
        XCTAssertEqual(outputLeft.first!, 1, accuracy: 1e-6)
        XCTAssertEqual(outputRight.first!, 1, accuracy: 1e-6)
    }

    func testFifoWrapPreservesOrderAcrossEightFeeds() {
        let renderers = (0..<8).map { _ in impulseRenderer(.FL, gain: 0.125) }
        let processor = makeTestProcessor(renderers, speakers: Array(repeating: .LFE, count: 8))
        let size = 4096
        var frame = 0
        for _ in 0..<6 {
            let input = ramp(frame: &frame, count: size, divisor: 100_000)
            let (left, right) = input.withUnsafeBufferPointer {
                processor.render(Array(repeating: $0.baseAddress, count: 8), frames: size)
            }
            for index in 0..<size {
                XCTAssertEqual(left[index], input[index], accuracy: 1e-4)
                XCTAssertEqual(right[index], input[index], accuracy: 1e-4)
            }
        }
    }

    func testTenSecondsOfStereoInputAcrossPerformanceCallbackSizes() {
        let sampleRate = 48_000
        let callbackSizes = [128, 512, 1024]
        var processedFrames = 0
        var finalLeftOutput: [Float] = []
        var finalRightOutput: [Float] = []

        measure {
            for size in callbackSizes {
                let processor = makeProcessor(rendererCount: 1)
                let input = [Float](repeating: 0.25, count: size)
                var leftOutput = [Float](repeating: 0, count: size)
                var rightOutput = [Float](repeating: 0, count: size)
                processedFrames = 0
                while processedFrames < sampleRate * 10 {
                    input.withUnsafeBufferPointer {
                        processor.process(inputChannels: [$0.baseAddress, $0.baseAddress], inputChannelCount: 2,
                                          inputOffset: 0, leftOutput: &leftOutput, rightOutput: &rightOutput, frameCount: size)
                    }
                    processedFrames += size
                }
                finalLeftOutput = leftOutput
                finalRightOutput = rightOutput
            }
        }

        XCTAssertGreaterThanOrEqual(processedFrames, sampleRate * 10)
        XCTAssertTrue(finalLeftOutput.allSatisfy { $0.isFinite })
        XCTAssertTrue(finalRightOutput.allSatisfy { $0.isFinite })
    }
}

final class SpatialRendererCrossfaderTests: XCTestCase {
    private let fadeLength = 1_024

    private func makeState(gain: Float) -> HRIRManager.RendererState {
        HRIRManager.RendererState(renderers: [impulseRenderer(.FL, gain: gain)], inputChannelCount: 2,
                                  fallbackSpeakers: [.FL, .FR], blockSize: blockSize)
    }

    private let wideSpeakers: [VirtualSpeaker] = [.FL, .FR, .FC, .LFE, .BL, .BR]

    private func makeWideState() -> HRIRManager.RendererState {
        let renderers = wideSpeakers.map { impulseRenderer($0, gain: 1) }
        return HRIRManager.RendererState(
            renderers: renderers, inputChannelCount: wideSpeakers.count, fallbackSpeakers: wideSpeakers,
            blockSize: blockSize)
    }

    private func makeCrossfader() -> SpatialRendererCrossfader {
        SpatialRendererCrossfader(primeLength: blockSize, fadeLength: fadeLength, maxFramesPerCallback: 4_096)
    }

    private final class Driver {
        let crossfader: SpatialRendererCrossfader
        private(set) var input: [Float] = []
        private(set) var outputLeft: [Float] = []
        private(set) var outputRight: [Float] = []
        init(_ crossfader: SpatialRendererCrossfader) { self.crossfader = crossfader }

        func assertTail(gain: Float, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertGreaterThanOrEqual(input.count, blockSize, file: file, line: line)
            XCTAssertEqual(outputLeft.count, input.count, file: file, line: line)
            for (actual, sample) in zip(outputLeft.suffix(blockSize), input.suffix(blockSize)) {
                XCTAssertEqual(actual, sample * gain, accuracy: 1e-5, file: file, line: line)
            }
        }

        func run(callbacks: Int, size: Int = 512) {
            for _ in 0..<callbacks {
                let chunk = (input.count..<(input.count + size)).map {
                    Float(sin(2 * Double.pi * 480 * Double($0) / 48_000))
                }
                let (left, right) = crossfader.render(chunk)
                input.append(contentsOf: chunk)
                outputLeft.append(contentsOf: left)
                outputRight.append(contentsOf: right)
            }
        }
    }

    /// Drives a wide fallback with non-front content so both crossfade
    /// directions exercise the shared downmix operation.
    private final class WideDriver {
        let crossfader: SpatialRendererCrossfader
        let signals: [Float] = [0, 0, 1, 0, 2, 3]
        private(set) var outputLeft: [Float] = []
        private(set) var outputRight: [Float] = []

        init(_ crossfader: SpatialRendererCrossfader) { self.crossfader = crossfader }

        func run(callbacks: Int, size: Int = 512) {
            for _ in 0..<callbacks {
                let input = signals.flatMap { repeatElement($0, count: size) }
                var left = [Float](repeating: .nan, count: size)
                var right = [Float](repeating: .nan, count: size)
                input.withUnsafeBufferPointer { samples in
                    let channels: [UnsafePointer<Float>?] = signals.indices.map { samples.baseAddress! + $0 * size }
                    if !crossfader.processIfNeeded(inputChannels: channels, inputChannelCount: channels.count,
                                                   leftOutput: &left, rightOutput: &right, frameCount: size) {
                        StereoDownmixGains.downmix(inputChannels: channels, inputChannelCount: channels.count,
                                                   inputOffset: 0, inputSpeakers: [.FL, .FR, .FC, .LFE, .BL, .BR],
                                                   outputLeft: &left, outputRight: &right, frameCount: size)
                    }
                }
                outputLeft.append(contentsOf: left)
                outputRight.append(contentsOf: right)
            }
        }
    }

    private func maximumStepDelta(_ samples: [Float]) -> Float {
        var maximum: Float = 0
        for index in 1..<samples.count { maximum = max(maximum, abs(samples[index] - samples[index - 1])) }
        return maximum
    }

    // A level jump produces a large second difference even where a smooth signal is steep.
    private func maximumCurvature(_ samples: [Float]) -> Float {
        var maximum: Float = 0
        for index in 2..<samples.count {
            let curvature = abs(samples[index] - 2 * samples[index - 1] + samples[index - 2])
            maximum = max(maximum, curvature)
        }
        return maximum
    }

    func testSwapProducesNoOutputDiscontinuity() {
        let crossfader = makeCrossfader()
        let driver = Driver(crossfader)
        let stateA = makeState(gain: 1)
        let stateB = makeState(gain: 0.5)

        crossfader.observe(stateA)
        driver.run(callbacks: 6)
        crossfader.observe(stateB)
        driver.run(callbacks: 8)

        // A hard swap steps by ~0.5 (the gain delta times the sine peak);
        // smooth rendering of even a 1.707-amplitude mix stays below 0.01.
        XCTAssertLessThan(maximumCurvature(driver.outputLeft), 0.1)
        XCTAssertLessThan(maximumCurvature(driver.outputRight), 0.1)
        XCTAssertTrue(driver.outputLeft.allSatisfy { $0.isFinite })
    }

    func testFadeCompletesOnIncomingState() {
        let crossfader = makeCrossfader()
        let driver = Driver(crossfader)
        crossfader.observe(makeState(gain: 1))
        driver.run(callbacks: 6)
        crossfader.observe(makeState(gain: 0.5))
        driver.run(callbacks: 8)

        XCTAssertFalse(crossfader.isFadingForTesting)
        driver.assertTail(gain: 0.5)
    }

    func testRetiredStateIsHandedToControlThreadAndDrained() {
        let crossfader = makeCrossfader()
        let driver = Driver(crossfader)
        crossfader.observe(makeState(gain: 1))
        driver.run(callbacks: 6)
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 0) // faded in from passthrough

        crossfader.observe(makeState(gain: 0.5))
        driver.run(callbacks: 8)

        XCTAssertEqual(crossfader.retiredStateCountForTesting, 1)
        crossfader.drainRetiredStates()
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 0)
    }

    func testRapidDoubleSwitchSettlesOnNewestState() {
        let crossfader = makeCrossfader()
        let driver = Driver(crossfader)
        crossfader.observe(makeState(gain: 1))
        driver.run(callbacks: 6)

        crossfader.observe(makeState(gain: 0.5))
        driver.run(callbacks: 1) // still priming
        crossfader.observe(makeState(gain: 0.25))
        driver.run(callbacks: 12)

        XCTAssertFalse(crossfader.isFadingForTesting)
        XCTAssertLessThan(maximumStepDelta(driver.outputLeft), 0.1)
        driver.assertTail(gain: 0.25)
    }

    func testRetirementSaturationEventuallyReachesNewestState() {
        let crossfader = makeCrossfader()
        let driver = Driver(crossfader)
        var newest: HRIRManager.RendererState?

        for index in 1...20 {
            newest = makeState(gain: Float(index) / 20)
            crossfader.observe(newest)
            driver.run(callbacks: 1)
        }

        for _ in 0..<40 {
            crossfader.drainRetiredStates()
            driver.run(callbacks: 1)
            if !crossfader.isFadingForTesting, crossfader.activeStateForTesting === newest { break }
        }

        XCTAssertFalse(crossfader.isFadingForTesting)
        XCTAssertTrue(crossfader.activeStateForTesting === newest)
        crossfader.drainRetiredStates()
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 0)
    }

    func testRemovingPresetFadesToPassthrough() {
        let crossfader = makeCrossfader()
        let driver = Driver(crossfader)
        crossfader.observe(makeState(gain: 0.5))
        driver.run(callbacks: 6)

        crossfader.observe(nil)
        XCTAssertTrue(crossfader.isFadingForTesting)
        driver.run(callbacks: 4)

        XCTAssertFalse(crossfader.isFadingForTesting)
        XCTAssertLessThan(maximumStepDelta(driver.outputLeft), 0.1)
        driver.assertTail(gain: 1)
    }

    func testResetDropsStateWithoutFadingAndRetiresIt() {
        let crossfader = makeCrossfader()
        let driver = Driver(crossfader)
        let state = makeState(gain: 0.5)
        crossfader.observe(state)
        driver.run(callbacks: 6)

        crossfader.requestReset()
        driver.run(callbacks: 1)

        XCTAssertFalse(crossfader.isFadingForTesting)
        XCTAssertNil(crossfader.activeStateForTesting)
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 1)
        driver.assertTail(gain: 1)
    }

    func testWidePassthroughEndpointKeepsCenterAndSurroundDuringBothFades() {
        let crossfader = makeCrossfader()
        let driver = WideDriver(crossfader)
        let state = makeWideState()

        crossfader.observe(state)
        driver.run(callbacks: 4)
        let incoming = driver.outputLeft
        XCTAssertTrue(incoming.allSatisfy { abs($0) > 1e-5 })

        crossfader.observe(nil)
        let outgoingStart = driver.outputLeft.count
        driver.run(callbacks: 4)
        let outgoing = driver.outputLeft[outgoingStart...]
        XCTAssertTrue(outgoing.allSatisfy { abs($0) > 1e-5 })
        XCTAssertFalse(crossfader.isFadingForTesting)

        let expectedLeft: Float = 0.707 + 2 * 0.5
        let expectedRight: Float = 0.707 + 3 * 0.5
        for sample in driver.outputLeft.suffix(512) { XCTAssertEqual(sample, expectedLeft, accuracy: 1e-4) }
        for sample in driver.outputRight.suffix(512) { XCTAssertEqual(sample, expectedRight, accuracy: 1e-4) }
    }
}

#if DEBUG
// A renderer's DEBUG probe records which queue dropped the last reference.
final class SpatialDestructionProofTests: XCTestCase {
    private let audioKey = DispatchSpecificKey<Void>()
    private var audioQueue: DispatchQueue!
    private var recorder: SpatialRendererCrossfader.DestructionRecorder!

    private func makeState() -> HRIRManager.RendererState {
        SpatialRendererCrossfader.makeProbedStateForTesting(
            renderers: [impulseRenderer(.FL, gain: 1)], inputChannelCount: 2,
            fallbackSpeakers: [.FL, .FR], blockSize: blockSize)
    }

    private func publish(_ state: HRIRManager.RendererState?, to crossfader: SpatialRendererCrossfader, callbacks: Int = 1) {
        runAudio {
            crossfader.observe(state)
            self.drive(crossfader, callbacks: callbacks)
        }
    }

    private func drain(_ crossfader: SpatialRendererCrossfader, untilActive state: HRIRManager.RendererState?, limit: Int) {
        for _ in 0..<limit {
            crossfader.drainRetiredStates()
            runAudio { self.drive(crossfader, callbacks: 1) }
            if !crossfader.isFadingForTesting, crossfader.activeStateForTesting === state { break }
        }
        XCTAssertTrue(crossfader.activeStateForTesting === state)
        crossfader.drainRetiredStates()
    }

    private func runAudio(_ body: @escaping () -> Void) {
        let done = expectation(description: "audio phase")
        audioQueue.async {
            body()
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    private func drive(_ crossfader: SpatialRendererCrossfader, callbacks: Int, size: Int = 512) {
        let chunk = [Float](repeating: 0.25, count: size)
        var left = [Float](repeating: 0, count: size)
        var right = [Float](repeating: 0, count: size)
        chunk.withUnsafeBufferPointer { input in
            for _ in 0..<callbacks {
                _ = crossfader.processIfNeeded(inputChannels: [input.baseAddress, input.baseAddress],
                                                inputChannelCount: 2, leftOutput: &left,
                                                rightOutput: &right, frameCount: size)
            }
        }
    }

    override func setUp() {
        super.setUp()
        audioQueue = DispatchQueue(label: "test.spatial.audio")
        audioQueue.setSpecific(key: audioKey, value: ())
        recorder = SpatialRendererCrossfader.DestructionRecorder()
        SpatialRendererCrossfader.configureDestructionProbeForTesting(audioKey: audioKey, recorder: recorder)
    }

    override func tearDown() {
        SpatialRendererCrossfader.configureDestructionProbeForTesting(audioKey: nil, recorder: nil)
        audioQueue = nil
        recorder = nil
        super.tearDown()
    }

    func testABCDReplaceKeepsAudioDestructionAtZero() {
        let crossfader = SpatialRendererCrossfader(primeLength: blockSize)
        var states = (0..<4).map { _ in makeState() }
        let ids = states.map { ObjectIdentifier($0).hashValue }
        for (index, state) in states.enumerated() {
            publish(state, to: crossfader, callbacks: index == 0 ? 6 : 1)
        }
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)

        // Release test references to A, B, C before draining. D must stay active.
        var keepD = states.last
        states.removeAll()
        drain(crossfader, untilActive: keepD, limit: 40)
        let seen = recorder.snapshot.map(\.id)
        for id in ids.dropLast() {
            XCTAssertEqual(seen.filter { $0 == id }.count, 1, "id \(id)")
        }
        XCTAssertEqual(seen.filter { $0 == ids.last! }.count, 0)
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
        keepD = nil
        crossfader.cleanupAfterIOStopped()
    }

    func testNonFadingPendingOverwriteRetiresHeldPendingOffAudio() {
        // Block retirement while a pending state is overwritten outside a fade.
        let crossfader = SpatialRendererCrossfader(primeLength: blockSize)
        crossfader.forceRetireFailureForTesting = true
        var states = (0..<4).map { _ in makeState() }
        for state in states { publish(state, to: crossfader) }
        runAudio { self.drive(crossfader, callbacks: 8) }
        var extra = (0..<6).map { _ in makeState() }
        for state in extra { publish(state, to: crossfader) }
        runAudio { self.drive(crossfader, callbacks: 12) }
        // New publication while retirement cannot accept and a pending is
        // held outside a fade.
        var fresh: HRIRManager.RendererState? = makeState()
        let freshID = ObjectIdentifier(fresh!).hashValue
        let heldIDs = Set((states + extra).map { ObjectIdentifier($0).hashValue })
        publish(fresh, to: crossfader)
        crossfader.forceRetireFailureForTesting = false
        // The overwritten pending must not have died on audio: every recorded
        // destruction so far runs off audio, and the fresh state stays alive.
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
        let deadHeld = recorder.snapshot.map(\.id).filter { heldIDs.contains($0) }
        for id in Set(deadHeld) {
            XCTAssertEqual(deadHeld.filter { $0 == id }.count, 1, "held id \(id) destroyed more than once")
        }
        XCTAssertEqual(recorder.snapshot.map(\.id).filter { $0 == freshID }.count, 0)
        states.removeAll()
        extra.removeAll()
        fresh = nil
        crossfader.drainRetiredStates()
        crossfader.cleanupAfterIOStopped()
    }

    func testOverCapacityPublicationDefersWithoutAudioDestruction() {
        let crossfader = SpatialRendererCrossfader(primeLength: blockSize)
        // Publish from control, observe on audio. The test array keeps
        // every state alive, so a state that never reaches audio or a
        // retired slot reports no destruction until the array releases it.
        // Only states the audio side has retired may report destruction.
        var states = (0..<10).map { _ in makeState() }
        let ids = states.map { ObjectIdentifier($0).hashValue }
        for state in states { publish(state, to: crossfader) }
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
        XCTAssertLessThanOrEqual(crossfader.retiredStateCountForTesting, 4)
        var keep = states.last
        states.removeAll()
        drain(crossfader, untilActive: keep, limit: 60)
        let seen = recorder.snapshot.map(\.id)
        var retiredCount = 0
        for id in ids.dropLast() {
            let count = seen.filter { $0 == id }.count
            XCTAssertLessThanOrEqual(count, 1, "id \(id)")
            retiredCount += count
        }
        XCTAssertGreaterThan(retiredCount, 0)
        XCTAssertEqual(seen.filter { $0 == ids.last! }.count, 0)
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
        keep = nil
        crossfader.cleanupAfterIOStopped()
    }

    func testNonePublicationAndResetUnderSaturationReleaseOffAudio() {
        let crossfader = SpatialRendererCrossfader(primeLength: blockSize)
        var states = (0..<8).map { _ in makeState() }
        for state in states { publish(state, to: crossfader) }
        publish(nil, to: crossfader)
        runAudio {
            crossfader.requestReset()
            self.drive(crossfader, callbacks: 2)
        }
        states.removeAll()
        crossfader.drainRetiredStates()
        runAudio { self.drive(crossfader, callbacks: 2) }
        crossfader.cleanupAfterIOStopped()
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 0)
    }

    func testFailedFadeRetireHoldRetriesAfterControlDrain() {
        // The next successful drain must release a state held after a failed retirement.
        let crossfader = SpatialRendererCrossfader(primeLength: blockSize)
        var first: HRIRManager.RendererState? = makeState()
        var second: HRIRManager.RendererState? = makeState()
        publish(first, to: crossfader, callbacks: 6)
        publish(second, to: crossfader)
        crossfader.forceRetireFailureForTesting = true
        runAudio { self.drive(crossfader, callbacks: 4) }
        XCTAssertFalse(crossfader.isFadingForTesting)
        crossfader.forceRetireFailureForTesting = false
        crossfader.drainRetiredStates()
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 0)
        runAudio { self.drive(crossfader, callbacks: 2) }
        XCTAssertGreaterThan(crossfader.retiredStateCountForTesting, 0)
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
        first = nil
        second = nil
        crossfader.drainRetiredStates()
        crossfader.cleanupAfterIOStopped()
    }

    func testStopCleanupReleasesStorage() {
        let crossfader = SpatialRendererCrossfader(primeLength: blockSize)
        var state: HRIRManager.RendererState? = makeState()
        publish(state, to: crossfader, callbacks: 6)
        state = nil
        crossfader.cleanupAfterIOStopped()
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 0)
        XCTAssertNil(crossfader.activeStateForTesting)
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
    }
}
#endif

final class SpatialRendererCrossfaderPerformanceTests: XCTestCase {
    private let channelSpeakers = InputLayout.surround71.channels
    private func makeState(speakers: [VirtualSpeaker], seed: UInt64, rightOffset: UInt64) -> HRIRManager.RendererState {
        let renderers = noiseRenderers(speakers, frames: 4_320, gain: 1, seed: seed, rightOffset: rightOffset)
        return HRIRManager.RendererState(renderers: renderers, inputChannelCount: speakers.count,
                                         fallbackSpeakers: speakers, blockSize: blockSize)
    }

    func testEightChannelRepresentativeHRIRSwitchRunsFasterThanRealtime() {
        // Measure only processIfNeeded. Construct all states and prime the first one before timing.
        let targetCount = 24
        let states = (0...targetCount).map {
            makeState(speakers: channelSpeakers, seed: 1_000 + UInt64($0) * 10_000, rightOffset: 100)
        }
        let warmup = states[0]
        let targets = Array(states[1...])
        XCTAssertEqual(targets.count, targetCount)

        let channelCount = channelSpeakers.count
        XCTAssertEqual(channelCount, 8)

        // Preallocated distinct deterministic inputs per speaker.
        let inputBuffers: [UnsafeMutablePointer<Float>] = (0..<channelCount).map { _ in
            UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        }
        let leftBuffer = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        let rightBuffer = UnsafeMutablePointer<Float>.allocate(capacity: blockSize)
        defer {
            inputBuffers.forEach { $0.deallocate() }
            leftBuffer.deallocate()
            rightBuffer.deallocate()
        }
        for channel in 0..<channelCount {
            for frame in 0..<blockSize {
                let phase = Double(channel) * 0.7
                let frequency = Double(120 + channel * 53)
                inputBuffers[channel][frame] =
                    0.125 * Float(sin(2.0 * Double.pi * frequency * Double(frame) / 48_000.0 + phase))
            }
        }
        let channelPtrs: [UnsafePointer<Float>?] = inputBuffers.map { UnsafePointer($0) }

        let crossfader = SpatialRendererCrossfader(primeLength: blockSize, maxFramesPerCallback: 4_096)

        // Warm-up outside timing so setup and priming do not enter the gate.
        crossfader.observe(warmup)
        var warmBlocks = 0
        channelPtrs.withUnsafeBufferPointer { pointers in
            while (crossfader.isFadingForTesting || crossfader.activeStateForTesting !== warmup), warmBlocks < 20 {
                _ = crossfader.processIfNeeded(
                    inputChannels: pointers.baseAddress!, inputChannelCount: channelCount, leftOutput: leftBuffer,
                    rightOutput: rightBuffer, frameCount: blockSize)
                warmBlocks += 1
            }
        }
        XCTAssertFalse(crossfader.isFadingForTesting)
        XCTAssertTrue(crossfader.activeStateForTesting === warmup)
        crossfader.drainRetiredStates()

        // Each distinct target fades over exactly three 512-frame blocks
        // (512 prime plus 1,024 fade), then holds five steady blocks. Timed
        // audio is 24 * 8 * 512 = 98,304 frames (2.048 seconds at 48 kHz).
        let steadyBlocksPerTarget = 5
        let expectedTimedBlocks = targetCount * (3 + steadyBlocksPerTarget)
        let renderedFrames = expectedTimedBlocks * blockSize
        let audioSeconds = Double(renderedFrames) / 48_000
        XCTAssertGreaterThanOrEqual(audioSeconds, 2.0)

        var callbackElapsed: Double = 0
        var completedTargets = 0
        var timedBlocks = 0
        let totalStart = DispatchTime.now().uptimeNanoseconds
        channelPtrs.withUnsafeBufferPointer { pointers in
            let inputBase = pointers.baseAddress!
            for target in targets {
                // Control work: publish the next distinct target. Not timed
                // in the callback region.
                crossfader.observe(target)
                var fadeBlocks = 0
                while true {
                    let callbackStart = DispatchTime.now().uptimeNanoseconds
                    _ = crossfader.processIfNeeded(
                        inputChannels: inputBase, inputChannelCount: channelCount, leftOutput: leftBuffer,
                        rightOutput: rightBuffer, frameCount: blockSize)
                    let callbackEnd = DispatchTime.now().uptimeNanoseconds
                    callbackElapsed += Double(callbackEnd - callbackStart) / 1_000_000_000
                    timedBlocks += 1
                    fadeBlocks += 1
                    // Validation stays outside the callback timing region.
                    for index in 0..<blockSize {
                        XCTAssertTrue(leftBuffer[index].isFinite)
                        XCTAssertTrue(rightBuffer[index].isFinite)
                        XCTAssertLessThanOrEqual(abs(leftBuffer[index]), 2.0)
                        XCTAssertLessThanOrEqual(abs(rightBuffer[index]), 2.0)
                    }
                    if !crossfader.isFadingForTesting { break }
                    XCTAssertLessThan(fadeBlocks, 20, "distinct-target fade did not complete")
                }
                XCTAssertFalse(crossfader.isFadingForTesting)
                XCTAssertTrue(crossfader.activeStateForTesting === target, "fade completed on the wrong target")
                completedTargets += 1
                // Control work: release retired states. Not callback timed.
                crossfader.drainRetiredStates()
                for _ in 0..<steadyBlocksPerTarget {
                    let callbackStart = DispatchTime.now().uptimeNanoseconds
                    _ = crossfader.processIfNeeded(
                        inputChannels: inputBase, inputChannelCount: channelCount, leftOutput: leftBuffer,
                        rightOutput: rightBuffer, frameCount: blockSize)
                    let callbackEnd = DispatchTime.now().uptimeNanoseconds
                    callbackElapsed += Double(callbackEnd - callbackStart) / 1_000_000_000
                    timedBlocks += 1
                    for index in 0..<blockSize {
                        XCTAssertTrue(leftBuffer[index].isFinite)
                        XCTAssertTrue(rightBuffer[index].isFinite)
                        XCTAssertLessThanOrEqual(abs(leftBuffer[index]), 2.0)
                        XCTAssertLessThanOrEqual(abs(rightBuffer[index]), 2.0)
                    }
                }
                XCTAssertFalse(crossfader.isFadingForTesting)
                XCTAssertTrue(crossfader.activeStateForTesting === target)
            }
        }
        let totalEnd = DispatchTime.now().uptimeNanoseconds
        let totalElapsed = Double(totalEnd - totalStart) / 1_000_000_000

        XCTAssertEqual(completedTargets, targetCount)
        XCTAssertEqual(timedBlocks, expectedTimedBlocks)
        XCTAssertEqual(crossfader.retiredStateCountForTesting, 0)
        let callbackRatio = callbackElapsed / audioSeconds
        let totalRatio = totalElapsed / audioSeconds
        print(
            "eight-channel 24-distinct-target switch: callback \(callbackElapsed)s "
                + "(ratio \(callbackRatio)), total \(totalElapsed)s (ratio \(totalRatio)) "
                + "for \(audioSeconds)s of audio, completed \(completedTargets)/\(targetCount)")
        XCTAssertLessThan(
            callbackElapsed, audioSeconds,
            "eight-channel 24-distinct-target switch callback elapsed \(callbackElapsed)s "
                + "for \(audioSeconds)s of audio (ratio \(callbackRatio))")
    }

    func testTwoAndSixteenChannelTransitionsCompleteAcrossCallbackSizes() {
        var maximumCallbackSeconds: Double = 0
        var casesRun = 0
        for inputCount in [2, 16] {
            let fallback = InputLayout.detect(channelCount: inputCount).channels
            XCTAssertEqual(fallback.count, inputCount)
            for callbackSize in [64, 300, 512, 513, 4096] {
                let seedBase = UInt64(200_000 + inputCount * 1_000 + callbackSize)
                let stateA = makeState(speakers: fallback, seed: seedBase, rightOffset: 10_000)
                let stateB = makeState(speakers: fallback, seed: seedBase + 100_000, rightOffset: 10_000)
                let crossfader = SpatialRendererCrossfader(primeLength: blockSize, maxFramesPerCallback: 4_096)
                var storage = [Float](repeating: 0, count: inputCount * callbackSize)
                for channel in 0..<inputCount {
                    for frame in 0..<callbackSize {
                        storage[channel * callbackSize + frame] = 0.125 * Float(
                            sin(2.0 * Double.pi * Double(90 + channel * 41) * Double(frame) / 48_000.0
                                + Double(channel) * 0.3)
                        )
                    }
                }
                var left = [Float](repeating: .nan, count: callbackSize)
                var right = [Float](repeating: .nan, count: callbackSize)

                func driveUntilActive(_ wanted: HRIRManager.RendererState?, label: String) {
                    var callbacks = 0
                    while callbacks < 64 {
                        var callbackSeconds: Double = 0
                        storage.withUnsafeMutableBufferPointer { storageBuffer in
                            let base = UnsafePointer(storageBuffer.baseAddress!)
                            let ptrs: [UnsafePointer<Float>?] = (0..<inputCount).map {
                                base.advanced(by: $0 * callbackSize)
                            }
                            ptrs.withUnsafeBufferPointer { channelPointers in
                                left.withUnsafeMutableBufferPointer { leftPtr in
                                    right.withUnsafeMutableBufferPointer { rightPtr in
                                        let start = DispatchTime.now().uptimeNanoseconds
                                        _ = crossfader.processIfNeeded(
                                            inputChannels: channelPointers.baseAddress!, inputChannelCount: inputCount,
                                            leftOutput: leftPtr.baseAddress!, rightOutput: rightPtr.baseAddress!,
                                            frameCount: callbackSize)
                                        let end = DispatchTime.now().uptimeNanoseconds
                                        callbackSeconds = Double(end - start) / 1_000_000_000
                                    }
                                }
                            }
                        }
                        maximumCallbackSeconds = max(maximumCallbackSeconds, callbackSeconds)
                        callbacks += 1
                        for sample in left { XCTAssertTrue(sample.isFinite, "\(label) left non-finite") }
                        for sample in right { XCTAssertTrue(sample.isFinite, "\(label) right non-finite") }
                        if !crossfader.isFadingForTesting, crossfader.activeStateForTesting === wanted { break }
                    }
                    XCTAssertFalse(
                        crossfader.isFadingForTesting,
                        "\(label) fade did not complete (\(inputCount)ch \(callbackSize)fr)")
                    XCTAssertTrue(
                        crossfader.activeStateForTesting === wanted,
                        "\(label) wrong final state (\(inputCount)ch \(callbackSize)fr)")
                }

                crossfader.observe(stateA)
                driveUntilActive(stateA, label: "initial")
                crossfader.drainRetiredStates()
                crossfader.observe(stateB)
                driveUntilActive(stateB, label: "switched")
                crossfader.drainRetiredStates()
                XCTAssertEqual(crossfader.retiredStateCountForTesting, 0)
                casesRun += 1
            }
        }
        print(
            "transition correctness: \(casesRun) cases (2/16 inputs x 5 callback sizes), "
                + "maximum callback \(maximumCallbackSeconds)s")
        XCTAssertEqual(casesRun, 10)
    }
}

func makeRandom(seed: UInt64) -> () -> UInt64 {
    var state = seed
    return {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

private func noiseRenderers(
    _ speakers: [VirtualSpeaker], frames: Int, gain: Float, seed: UInt64, rightOffset: UInt64
) -> [VirtualSpeakerRenderer] {
    func impulse(seed: UInt64) -> [Float] {
        let random = makeRandom(seed: seed)
        let taps = (0..<frames).map { index -> Float in
            let amplitude = Float(random() % 1000) / 1000 - 0.5
            return amplitude * pow(0.996, Float(index))
        }
        let energy = taps.reduce(0) { $0 + abs($1) }
        return taps.map { $0 / energy * gain }
    }
    return speakers.enumerated().map { index, speaker in
        let leftSeed = seed + UInt64(index)
        let engine = try! XCTUnwrap(StereoConvolutionEngine(
            leftEarHRIR: impulse(seed: leftSeed), rightEarHRIR: impulse(seed: leftSeed + rightOffset), blockSize: blockSize
        ))
        return VirtualSpeakerRenderer(speaker: speaker, convolver: engine)
    }
}

// A previous switch to passthrough produced a full-scale transient on headphones.
// A 0.5 sine and normalized responses leave headroom even during equal-power fades.
final class RenderSafetySoakTests: XCTestCase {
    private func makeState(tapCount: Int, gain: Float, seed: UInt64) -> HRIRManager.RendererState {
        let renderers = noiseRenderers([.FL, .FR], frames: tapCount * blockSize, gain: gain, seed: seed, rightOffset: 100)
        return HRIRManager.RendererState(renderers: renderers, inputChannelCount: 2,
                                         fallbackSpeakers: [.FL, .FR], blockSize: blockSize)
    }

    private final class SoakDriver {
        let crossfader: SpatialRendererCrossfader
        private(set) var peak: Float = 0
        private(set) var frames = 0

        init(_ crossfader: SpatialRendererCrossfader) { self.crossfader = crossfader }

        func run(size: Int, mono: Bool, file: StaticString = #filePath, line: UInt = #line) {
            let chunk = (frames..<(frames + size)).map { 0.5 * Float(sin(2 * Double.pi * 480 * Double($0) / 48_000)) }
            frames += size
            let (left, right) = crossfader.render(chunk, mono: mono)
            for channel in [left, right] {
                for sample in channel {
                    XCTAssertTrue(sample.isFinite, "non-finite output at frame \(frames)", file: file, line: line)
                    XCTAssertLessThanOrEqual(abs(sample), 2.0, "output exceeded blast bound at frame \(frames)", file: file, line: line)
                    peak = max(peak, abs(sample))
                }
            }
        }
    }

    private func makeSoakCrossfader() -> SpatialRendererCrossfader {
        SpatialRendererCrossfader(primeLength: blockSize, maxFramesPerCallback: 4_096)
    }

    func testSteadyStateRandomizedCallbacksStayFiniteAndBounded() {
        let crossfader = makeSoakCrossfader()
        let driver = SoakDriver(crossfader)
        let random = makeRandom(seed: 0xA11CE)
        crossfader.observe(makeState(tapCount: 7, gain: 1, seed: 42))

        for callback in 0..<600 {
            let size = 1 + Int(random() % 4_096)
            driver.run(size: size, mono: callback % 3 == 0)
            if callback % 50 == 49 { crossfader.drainRetiredStates() }
        }

        XCTAssertGreaterThan(driver.frames, 1_000_000)
        XCTAssertLessThanOrEqual(driver.peak, 0.75)
    }

    func testSwitchStormIncludingRemovalToPassthroughStaysFiniteAndBounded() {
        let crossfader = makeSoakCrossfader()
        let driver = SoakDriver(crossfader)
        let random = makeRandom(seed: 0xBEEF)
        let stateA = makeState(tapCount: 7, gain: 1, seed: 42)
        let stateB = makeState(tapCount: 1, gain: 0.8, seed: 7)
        let stateC = makeState(tapCount: 3, gain: 0.9, seed: 99)

        // Mirrors the reported incident: HRIR playing, then rapid switches,
        // then HRIR -> None on the live pipeline.
        crossfader.observe(stateA)
        for _ in 0..<20 { driver.run(size: 1 + Int(random() % 4_096), mono: false) }

        crossfader.observe(stateB)
        for _ in 0..<3 { driver.run(size: 1 + Int(random() % 4_096), mono: true) }
        crossfader.observe(stateC)
        for _ in 0..<2 { driver.run(size: 1 + Int(random() % 4_096), mono: false) }

        // Deactivate while a fade is still in flight (None during priming/fade).
        crossfader.observe(nil)
        for _ in 0..<3 { driver.run(size: 1 + Int(random() % 4_096), mono: false) }
        crossfader.requestReset()
        driver.run(size: 1 + Int(random() % 4_096), mono: false)

        // Back to convolution, then out again — the exact HRIR -> None action.
        crossfader.observe(stateB)
        for _ in 0..<10 { driver.run(size: 1 + Int(random() % 4_096), mono: false) }
        crossfader.observe(nil)
        crossfader.drainRetiredStates()

        for _ in 0..<64 {
            guard crossfader.isFadingForTesting else { break }
            driver.run(size: 1 + Int(random() % 4_096), mono: false)
        }
        XCTAssertFalse(crossfader.isFadingForTesting, "removal fade never completed")
        XCTAssertLessThanOrEqual(driver.peak, 0.75)
    }

    func testAdapterResetStormStaysFiniteAndBounded() {
        let renderers = noiseRenderers([.FL, .FR], frames: 5 * blockSize, gain: 1, seed: 3, rightOffset: 10)
        let processor = makeTestProcessor(renderers)
        let random = makeRandom(seed: 0xC0FFEE)
        var frame = 0
        var peak: Float = 0

        for block in 0..<400 {
            let size = 1 + Int(random() % 4_096)
            var chunk = [Float](repeating: 0, count: size)
            for index in 0..<size {
                chunk[index] = 0.5 * Float(sin(2 * Double.pi * 300 * Double(frame + index) / 48_000))
            }
            frame += size
            let (left, right) = processor.render(left: chunk, right: block % 5 == 0 ? nil : chunk)
            for channel in [left, right] {
                for sample in channel {
                    XCTAssertTrue(sample.isFinite, "non-finite output in block \(block)")
                    XCTAssertLessThanOrEqual(abs(sample), 2.0, "output exceeded blast bound in block \(block)")
                    peak = max(peak, abs(sample))
                }
            }
            if block % 37 == 36 { processor.reset() }
        }

        XCTAssertLessThanOrEqual(peak, 0.75)
    }
}

// A 1-based integer ramp identifies each frame. Zero is reserved for inserted silence.
// The first midstream underflow should prime the FIFO once, without further gaps.
final class FIFOCushionCharacterizationTests: XCTestCase {
    private func driveRamp(_ processor: RealtimeAudioProcessor, size: Int, callbackCount: Int, startFrame: Int = 0) -> (
        output: [Float], fedFrames: Int
    ) {
        var output: [Float] = []
        output.reserveCapacity(size * callbackCount)
        var frame = startFrame
        for _ in 0..<callbackCount {
            let input = ramp(frame: &frame, count: size)
            let silence = [Float](repeating: 0, count: size)
            let (left, right) = processor.render(left: input, right: silence)
            output.append(contentsOf: left)
            XCTAssertEqual(left, right, "ears must match with silent channel 1 (size \(size))")
        }
        return (output, frame - startFrame)
    }

    private func zeroRuns(in output: [Float]) -> [(start: Int, end: Int, length: Int)] {
        var runs: [(Int, Int, Int)] = []
        var index = 0
        while index < output.count {
            if output[index] == 0 {
                var end = index
                while end + 1 < output.count, output[end + 1] == 0 { end += 1 }
                runs.append((index, end, end - index + 1))
                index = end + 1
            } else {
                index += 1
            }
        }
        return runs
    }

    /// Delay of output position `at` = at - fedFrameIndex(value). The integer
    /// ramp value is the 1-based fed frame number; the FFT round-trip adds
    /// sub-0.5 error, so round before decoding.
    private func delay(at position: Int, value: Float) -> Int { position - (Int(value.rounded()) - 1) }

    private func checkSettledDelay(_ output: [Float], expectedDelay: Int, label: String) {
        // Decode near the last gap before FFT rounding error can exceed half a frame.
        let runs = zeroRuns(in: output)
        let windowStart = runs.last.map { $0.end + 1 } ?? 0
        let windowEnd = min(output.count, windowStart + 20_000)
        XCTAssertGreaterThan(windowEnd - windowStart, 0, "\(label): empty delay window")
        for position in windowStart..<windowEnd {
            let value = output[position]
            XCTAssertNotEqual(value, 0, "\(label): interior silence at \(position)")
            XCTAssertEqual(
                value, Float(Int(value.rounded())), accuracy: Float(0.5),
                "\(label): sample no longer identifies its input frame at \(position)")
            XCTAssertEqual(delay(at: position, value: value), expectedDelay, "\(label): delay at \(position)")
        }
    }

    func testUnaffectedSizesKeepSubBlockLatencyWithoutInteriorGaps() {
        // 64/128/256/512/4096 never underflow mid-stream, so the cushion must
        // never arm: their warm-up silence stays below one block and the tail
        // delay stays at that same sub-block value.
        let expectations: [(size: Int, zeros: Int, delay: Int)] = [
            (64, 448, 448), (128, 384, 384), (256, 256, 256), (512, 0, 0), (4096, 0, 0),
        ]
        for (size, zeros, expectedDelay) in expectations {
            let processor = makeRampProcessor()
            let callbacks = max(300, 131_072 / size)
            let (output, _) = driveRamp(processor, size: size, callbackCount: callbacks)
            let runs = zeroRuns(in: output)
            XCTAssertEqual(runs.count, zeros == 0 ? 0 : 1, "size \(size): expected one warm-up run, got \(runs.count)")
            if zeros > 0 {
                XCTAssertEqual(runs[0].start, 0, "size \(size): silence must lead")
                XCTAssertEqual(runs[0].length, zeros, "size \(size): warm-up length")
            }
            checkSettledDelay(output, expectedDelay: expectedDelay, label: "size \(size)")
        }
    }

    func testFixed513SettlesAfterOneBlockWithNoLaterGaps() {
        // Worst scattered stutter without the fix: 511 one-frame gaps spread
        // over ~282k frames (~5.5 s at 48 kHz). With the cushion the whole
        // 512-frame total lands in one stretch and the tail delay is 512.
        let processor = makeRampProcessor()
        // 700 callbacks x 513 = 359,100 frames, past the old warm-up period.
        let (output, _) = driveRamp(processor, size: 513, callbackCount: 700)
        let runs = zeroRuns(in: output)
        XCTAssertEqual(runs.count, 1, "expected a single primed run, got \(runs.count)")
        XCTAssertEqual(runs[0].start, 512, "primed run must start after the first block")
        XCTAssertEqual(runs[0].length, 512, "primed run must total exactly one block")
        checkSettledDelay(output, expectedDelay: 512, label: "fixed 513")
    }

    func testFixed300SettlesAfterOneBlockWithNoLaterGaps() {
        let processor = makeRampProcessor()
        // 3,000 callbacks x 300 = 900,000 frames, past the old warm-up spread.
        let (output, _) = driveRamp(processor, size: 300, callbackCount: 3_000)
        let runs = zeroRuns(in: output)
        XCTAssertEqual(runs.count, 2, "expected warm-up plus one cushion, got \(runs.count)")
        XCTAssertEqual(runs[0].start, 0, "first run must lead")
        XCTAssertEqual(runs[0].length, 300, "initial 300-frame silence")
        XCTAssertEqual(runs[1].start, 812, "cushion must start after first mid-stream underflow")
        XCTAssertEqual(runs[1].length, 212, "cushion finishes the 512 total (300 + 212)")
        XCTAssertEqual(runs.reduce(0) { $0 + $1.length }, 512, "total inserted silence must equal one block")
        checkSettledDelay(output, expectedDelay: 512, label: "fixed 300")
    }

    func testVariableSequencePreservesOrderAndArmsAtMostOnce() {
        // The plan's variable pattern, run long enough to wrap the ring many
        // times and to pass the old 513 warm-up span. The integer ramp stays
        // exact in Float32 (fed frames < 2^24), so zero still means silence.
        let pattern = [300, 512, 200, 700, 128]
        let processor = makeRampProcessor()
        var output: [Float] = []
        var frame = 0
        for _ in 0..<200 {
            for size in pattern {
                let input = ramp(frame: &frame, count: size)
                let silence = [Float](repeating: 0, count: size)
                let (left, right) = processor.render(left: input, right: silence)
                XCTAssertEqual(left, right, "ears must match on variable callbacks")
                output.append(contentsOf: left)
            }
        }

        let runs = zeroRuns(in: output)
        XCTAssertEqual(runs.count, 2, "expected warm-up plus one cushion, got \(runs.count)")
        XCTAssertEqual(runs[0].start, 0)
        XCTAssertEqual(runs[0].length, 300)
        XCTAssertEqual(runs[1].start, 812)
        XCTAssertEqual(runs[1].length, 212)

        // Order: delivered values strictly increase, each exactly once, and
        // none runs ahead of the fed input.
        let delivered = output.filter { $0 != 0 }
        let rounded = delivered.map { $0.rounded() }
        XCTAssertEqual(rounded, rounded.sorted())
        XCTAssertEqual(Set(rounded).count, rounded.count)
        XCTAssertTrue(delivered.allSatisfy { $0 <= Float(frame) + 0.5 })
        checkSettledDelay(output, expectedDelay: 512, label: "variable pattern")
    }

    func testUnaffectedReferenceOutputIsUnchanged() {
        // Reference sequences for sizes that must not gain latency: the exact
        // output stream recorded from the cushion algorithm. Any extra priming
        // on these sizes changes the leading-zero count and fails here.
        let expectations: [(size: Int, callbacks: Int, leadingZeros: Int, firstValue: Float?)] = [
            (64, 300, 448, 1), (128, 300, 384, 1), (256, 300, 256, 1), (512, 4, 0, 1), (4096, 6, 0, 1),
        ]
        for (size, callbacks, leadingZeros, firstValue) in expectations {
            let processor = makeRampProcessor()
            let (output, _) = driveRamp(processor, size: size, callbackCount: callbacks)
            var leading = 0
            while leading < output.count, output[leading] == 0 { leading += 1 }
            XCTAssertEqual(leading, leadingZeros, "size \(size): reference lead changed")
            if let firstValue {
                XCTAssertEqual(output[leading], firstValue, accuracy: Float(0.5), "size \(size): first value")
                XCTAssertEqual(output[leading + 1], 2, accuracy: Float(0.5), "size \(size): second value")
            } else {
                XCTAssertEqual(output.count, leading, "size \(size): expected all silence")
            }
        }
    }

    func testResetClearsPrimingState() {
        for (phase, size, count) in [("partial input", 256, 1), ("queued output", 4096, 2), ("priming", 513, 1)] {
            let processor = makeRampProcessor()
            _ = driveRamp(processor, size: size, callbackCount: count)
            processor.reset()
            let (output, _) = driveRamp(processor, size: 512, callbackCount: 2)
            XCTAssertEqual(output[0], 1, accuracy: 0.5, phase)
            XCTAssertEqual(output[512], 513, accuracy: 0.5, phase)
        }
    }

    func testCapacityBoundHoldsAtMaximumCallback() {
        // 4096-frame callbacks wrap the 4608-frame ring on every other call;
        // with unit-gain renderers the stream passes through block-aligned.
        let processor = makeRampProcessor()
        let (output, fed) = driveRamp(processor, size: 4096, callbackCount: 6)
        XCTAssertEqual(output.count, fed)
        var frame = 0
        for position in 0..<output.count {
            frame += 1
            XCTAssertEqual(output[position], Float(frame), accuracy: Float(0.5), "at \(position)")
        }
    }

    func testZeroFrameCallLeavesStreamUnchanged() {
        let processor = makeRampProcessor()
        _ = driveRamp(processor, size: 512, callbackCount: 2)
        var probe = [Float](repeating: .nan, count: 1)
        var probeRight = [Float](repeating: .nan, count: 1)
        let silent = [Float](repeating: 0, count: 1)
        silent.withUnsafeBufferPointer {
            processor.process(inputChannels: [$0.baseAddress, $0.baseAddress], inputChannelCount: 2,
                              inputOffset: 0, leftOutput: &probe, rightOutput: &probeRight, frameCount: 0)
        }
        XCTAssertTrue(probe[0].isNaN, "zero-frame call must not touch the output buffer")
        let (output, _) = driveRamp(processor, size: 512, callbackCount: 1, startFrame: 1024)
        XCTAssertEqual(output[0], 1025, accuracy: Float(0.5))
    }
}
