import XCTest
@testable import Airwave

private let blockSize = 512

private func impulseRenderer(_ speaker: VirtualSpeaker, gain: Float, right: Float? = nil) -> VirtualSpeakerRenderer {
    let engine = try! XCTUnwrap(StereoConvolutionEngine(leftEarHRIR: [gain], rightEarHRIR: [right ?? gain],
                                                        blockSize: blockSize))
    return VirtualSpeakerRenderer(speaker: speaker, convolver: engine)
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
    func testFIFOOnlyInsertsSilenceWhenPrimingAndNeverDropsInput() {
        let cases: [(sizes: [Int], gaps: [Range<Int>])] = [
            ([64], [0..<448]), ([128], [0..<384]), ([256], [0..<256]), ([512], []), ([4096], []),
            ([513], [512..<1024]), ([300], [0..<300, 812..<1024]),
            ([300, 512, 200, 700, 128], [0..<300, 812..<1024])
        ]
        for fixedLatency in [false, true] {
            let processor = RealtimeAudioProcessor(
                renderers: [impulseRenderer(.FL, gain: 1)], inputChannelCount: 2,
                fallbackSpeakers: [.FL, .FR], fixedLatency: fixedLatency)
            for (sizes, gaps) in cases {
                processor.reset()
                var sent = 0
                var received = 0
                let silence = fixedLatency ? [0..<blockSize] : gaps
                for callback in 0..<700 {
                    let size = sizes[callback % sizes.count]
                    // One-based frame numbers distinguish dropped samples from priming silence.
                    let ramp = (1...size).map { Float(1 + (sent + $0 - 1) % 1024) }
                    let output = withStereoInputs(ramp, nil) { inputs, l, r in
                        processor.process(inputChannels: inputs, inputChannelCount: 2, inputOffset: 0,
                                          leftOutput: l, rightOutput: r, frameCount: size)
                    }
                    XCTAssertEqual(output.left, output.right)
                    for sample in output.left {
                        let gap = sent < 1024 && silence.contains { $0.contains(sent) }
                        let expected = gap ? 0 : Float(1 + received % 1024)
                        guard abs(sample - expected) < 0.01 else {
                            return XCTFail("Sizes \(sizes), fixed \(fixedLatency), frame \(sent): \(sample) expected \(expected)")
                        }
                        sent += 1
                        if !gap { received += 1 }
                    }
                }
            }
        }
    }

    func testEightChannelsReachTheirOwnRenderersWithoutOverwritingOutputBounds() {
        let speakers: [VirtualSpeaker] = [.FL, .FR, .FC, .LFE, .BL, .BR, .SL, .SR]
        let renderers = speakers.enumerated().map { impulseRenderer($1, gain: Float($0 + 1)) }
        let processor = RealtimeAudioProcessor(renderers: renderers, inputChannelCount: 8, fallbackSpeakers: speakers)
        let input = [Float](repeating: 1, count: 4096)
        for channel in speakers.indices {
            var left = [Float](repeating: -1, count: input.count + 2)
            var right = left
            input.withUnsafeBufferPointer { samples in
                var inputs = [UnsafePointer<Float>?](repeating: nil, count: 8)
                inputs[channel] = samples.baseAddress
                left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in
                        processor.process(inputChannels: inputs, inputChannelCount: 8, inputOffset: 0,
                                          leftOutput: l.baseAddress! + 1, rightOutput: r.baseAddress! + 1,
                                          frameCount: input.count)
                    }
                }
            }
            for ear in [left, right] {
                XCTAssertEqual(ear.first, -1)
                XCTAssertEqual(ear.last, -1)
                XCTAssertTrue(ear.dropFirst().dropLast().allSatisfy { abs($0 - Float(channel + 1)) < 0.001 })
            }
        }
    }

    func testCrossfadeIsContinuousAndReturnsToPassthrough() {
        let fader = SpatialRendererCrossfader(primeLength: blockSize)
        let samples = [Float](repeating: 0.25, count: 512)
        var previous: Float = 0.25
        for gain: Float? in [1, 0.5, nil] {
            let state = gain.map {
                HRIRManager.RendererState(renderers: [impulseRenderer(.FL, gain: $0)], inputChannelCount: 2,
                                          fallbackSpeakers: [.FL, .FR], blockSize: blockSize)
            }
            fader.observe(state)
            for _ in 0..<5 {
                let output = fader.render(samples, mono: true)
                XCTAssertEqual(output.left, output.right)
                for sample in output.left {
                    XCTAssertEqual(sample, previous, accuracy: 0.001)
                    previous = sample
                }
            }
            XCTAssertEqual(previous, 0.25 * (gain ?? 1), accuracy: 1e-5)
        }
    }

    func testRapidSwitchesAndRemovalNeverProduceFullScaleTransient() throws {
        let fader = SpatialRendererCrossfader(primeLength: blockSize)
        let random = makeRandom(seed: 0xBEEF)
        var frame = 0
        for name in ["RoomSH1.0", "StageSH1.0", "NeutralSH1.0"] {
            let plan = try HRIRRenderPlan.prepare(url: TestResources.hrir(name), inputLayout: .stereo,
                                                  sampleRate: 48_000, blockSize: blockSize)
            let state = HRIRManager.RendererState(renderers: plan.renderers, inputChannelCount: 2,
                                                  fallbackSpeakers: [.FL, .FR], blockSize: blockSize)
            for callback in 0..<200 {
                if callback % 20 == 0 { fader.observe(state) }
                if callback % 20 == 1 || callback % 20 == 14 { fader.observe(nil) }
                if callback % 20 == 3 { fader.observe(state) }
                if callback % 53 == 52 { fader.requestReset() }
                let size = 1 + Int(random() % 4096)
                let samples = (frame..<(frame + size)).map { 0.1 * Float(sin(Double($0) * .pi / 50)) }
                let output = fader.render(samples, mono: callback % 3 == 0)
                XCTAssertTrue(output.left.allSatisfy { abs($0) <= 0.75 })
                XCTAssertTrue(output.right.allSatisfy { abs($0) <= 0.75 })
                frame += size
                if callback % 10 == 9 { fader.drainRetiredStates() }
            }
        }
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

#if DEBUG
final class RenderOwnershipTests: XCTestCase {
    let audioQueue = DispatchQueue(label: "test.render")
    let recorder = ParametricEqualizerProcessor.DestructionRecorder()
    private let key = DispatchSpecificKey<Void>()

    override func setUp() {
        audioQueue.setSpecific(key: key, value: ())
        SpatialRendererCrossfader.configureDestructionProbeForTesting(audioKey: key, recorder: recorder)
        ParametricEqualizerProcessor.configureDestructionProbeForTesting(audioKey: key, recorder: recorder)
    }

    override func tearDown() {
        SpatialRendererCrossfader.configureDestructionProbeForTesting(audioKey: nil, recorder: nil)
        ParametricEqualizerProcessor.configureDestructionProbeForTesting(audioKey: nil, recorder: nil)
        XCTAssertFalse(recorder.snapshot.isEmpty)
        XCTAssertEqual(recorder.audioThreadDestructionCount, 0)
    }

    func testSaturatedSpatialRetirementKeepsNewestRendererAndReleasesOthersOffAudio() {
        let fader = SpatialRendererCrossfader(primeLength: blockSize)
        let samples = [Float](repeating: 0.25, count: blockSize)
        var states = (0..<10).map { _ in
            SpatialRendererCrossfader.makeProbedStateForTesting(
                renderers: [impulseRenderer(.FL, gain: 1)], inputChannelCount: 2,
                fallbackSpeakers: [.FL, .FR], blockSize: blockSize)
        }
        for state in states {
            audioQueue.sync {
                fader.observe(state)
                _ = fader.render(samples)
            }
        }
        let newest = states.removeLast()
        states.removeAll()
        for _ in 0..<20 {
            fader.drainRetiredStates()
            audioQueue.sync { _ = fader.render(samples) }
        }
        XCTAssertTrue(fader.activeStateForTesting === newest)
        XCTAssertFalse(fader.isFadingForTesting)
        XCTAssertEqual(recorder.snapshot.count, 9)
        fader.cleanupAfterIOStopped()
    }
}
#endif
