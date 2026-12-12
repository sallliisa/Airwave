import XCTest
@testable import Airwave

final class AudioEffectGraphTests: XCTestCase {
    private func makeGraph(spatial: AudioSpatialEffect = SpatialGain(0)) -> AudioEffectGraph {
        AudioEffectGraph(spatial: spatial, equalizer: EqualizerRuntimeEffect())
    }

    private func route(sampleRate: Double, channels: Int = 2) throws -> ResolvedOutputRouting {
        let output = profileDevice(id: 1, uid: "test", name: "Test Output", channels: channels, rate: sampleRate)
        guard case .resolved(let routing) = OutputRoutingResolver.resolve(output: output) else {
            throw AudioRuntimeError.unsupportedOutput(output.name)
        }
        return routing
    }

    func testDeviceExcludedPresetLeavesPassthroughSamplesUnchanged() throws {
        let definition = try EqualizerAPOParser.parse(
            data: Data("Device: Other Output\nPreamp: -6 dB".utf8), filename: "Other.txt")
        let graph = makeGraph()

        let result = graph.prepare(for: try route(sampleRate: 48_000), equalizerDefinition: definition)
        XCTAssertNil(result.equalizerWarning)
        XCTAssertTrue(result.noEffectCanRun)
        let rendered = process(graph, left: [Float(1).nextUp, -0.0], right: [-1, -0.5])
        XCTAssertEqual(rendered.left.map(\.bitPattern), [Float(1).nextUp, -0.0].map(\.bitPattern))
        XCTAssertEqual(rendered.right, [-1, -0.5])
    }

    func testPresetPublishedDuringBypassFadeStillPlays() throws {
        let graph = makeGraph()
        let a = EqualizerDefinition(preampDB: -6.020599913)
        let b = EqualizerDefinition(preampDB: -12.041199826)
        _ = graph.prepare(for: try route(sampleRate: 48_000), equalizerDefinition: a)
        _ = processConstant(graph, frameCount: 960, value: 0.4)
        _ = graph.updateEqualizer(definition: nil)
        _ = processConstant(graph, frameCount: 100, value: 0.4)
        _ = graph.updateEqualizer(definition: b)
        _ = processConstant(graph, frameCount: 860, value: 0.4)
        let rendered = processConstant(graph, frameCount: 960, value: 0.4)
        XCTAssertEqual(rendered.left.last ?? .nan, 0.1, accuracy: 0.000001)
        XCTAssertEqual(rendered.right.last ?? .nan, 0.1, accuracy: 0.000001)
    }

    func testPortableConfigReevaluatesAtActualOutputRateAndPreservesLastGoodUpdate() throws {
        let definition = try EqualizerAPOParser.parse(data: Data("""
        Device: Test Output
        Stage: post-mix
        Eval: gain = -6.020599913
        If: sampleRate == 48000
            Preamp: `gain` dB
        ElseIf: sampleRate == 96000
            Preamp: `gain * 2` dB
        Else:
            Preamp: -3 dB
        EndIf:
        """.utf8), filename: "Portable.txt")
        let graph = makeGraph()
        for (rate, gain) in [(48_000.0, Float(0.5)), (96_000.0, Float(0.25))] {
            let result = graph.prepare(for: try route(sampleRate: rate), equalizerDefinition: definition)
            XCTAssertNil(result.equalizerWarning)
            let rendered = processConstant(graph, frameCount: 2048, value: 0.4)
            XCTAssertEqual(rendered.left.last ?? .nan, 0.4 * gain, accuracy: 0.000001)
            XCTAssertEqual(rendered.right.last ?? .nan, 0.4 * gain, accuracy: 0.000001)
        }

        let invalid = try EqualizerAPOParser.parse(
            data: Data("Eval: gain = readRegString(\"Windows\", \"value\")".utf8), filename: "Registry.txt")
        let warning = graph.updateEqualizer(definition: invalid).equalizerWarning
        XCTAssertEqual(warning?.filterLine, 1)
        XCTAssertTrue(warning?.reason.contains("Windows registry") == true)
        XCTAssertEqual(processConstant(graph, frameCount: 2048, value: 0.4).left.last ?? .nan, 0.1, accuracy: 0.000001)
    }

    func testLinkedHeadroomLimitsBothEarsAndRecoversAtTheSameRate() throws {
        let graph = makeGraph(spatial: SpatialGain(2))
        _ = graph.prepare(for: try route(sampleRate: 48_000), equalizerDefinition: nil)
        let peak = process(graph, left: [1, -0.5], right: [-0.25, 0.125])
        XCTAssertEqual(peak.left[0], 0.98, accuracy: 1e-6)
        XCTAssertEqual(peak.left[1], -0.49, accuracy: 1e-6)
        XCTAssertEqual(peak.right[0], -0.245, accuracy: 1e-6)
        XCTAssertEqual(peak.right[1], 0.1225, accuracy: 1e-6)

        var frame = 0
        for size in [300, 513, 1024, 4096, 128] {
            let output = processConstant(graph, frameCount: size, value: 0.1)
            XCTAssertEqual(output.left, output.right)
            XCTAssertEqual(output.left[0], 0.2 * min(1, 0.49 + Float(frame) / 4800), accuracy: 1e-5)
            frame += size
        }
    }

    func testWideDeviceFoldsCenterAndSurroundIntoStereo() throws {
        let graph = makeGraph()
        _ = graph.prepare(for: try route(sampleRate: 48_000, channels: 6), equalizerDefinition: nil)
        let mix = process(graph, channels: [1, 0, 1, 1, 0, 1])
        XCTAssertEqual(mix.left[0], 1.414, accuracy: 1e-4)
        XCTAssertEqual(mix.right[0], 1.207, accuracy: 1e-4)
    }

    func testBundledSpatialPresetsProduceAudibleOutputBelowTheCeiling() throws {
        for name in ["NeutralSH1.0", "RoomSH1.0", "StageSH1.0"] {
            let plan = try HRIRRenderPlan.prepare(url: TestResources.hrir(name), inputLayout: .stereo,
                                                  sampleRate: 48_000, blockSize: 512)
            let processor = RealtimeAudioProcessor(renderers: plan.renderers, inputChannelCount: 2,
                                                   fallbackSpeakers: [.FL, .FR], blockSize: 512, maxFramesPerCallback: 512)
            let graph = makeGraph(spatial: BundledRealtimeSpatialEffect(processor: processor))
            _ = graph.prepare(for: try route(sampleRate: 48_000), equalizerDefinition: EqualizerDefinition(preampDB: 6))
            for block in 0..<48 {
                let input = (0..<512).map { 0.8 * sin(Float(block * 512 + $0) * .pi / 24) }
                let output = process(graph, left: input, right: input)
                for ear in [output.left, output.right] {
                    XCTAssertTrue(ear.allSatisfy { abs($0) <= 0.98 }, name)
                    if block >= 24 { XCTAssertTrue(ear.contains { abs($0) > 0.01 }, name) }
                }
            }
        }
    }

    private func process(_ graph: AudioEffectGraph, left: [Float], right: [Float]?) -> StereoSamples {
        withStereoInputs(left, right) { channels, l, r in
            graph.process(inputChannels: channels, inputChannelCount: 2, outputLeft: l,
                          outputRight: r, frameCount: left.count)
        }
    }

    private func process(_ graph: AudioEffectGraph, channels: [Float]) -> StereoSamples {
        var left = [Float.nan]
        var right = [Float.nan]
        channels.withUnsafeBufferPointer { samples in
            let inputs: [UnsafePointer<Float>?] = samples.indices.map { samples.baseAddress! + $0 }
            graph.process(inputChannels: inputs, inputChannelCount: inputs.count, outputLeft: &left,
                          outputRight: &right, frameCount: 1)
        }
        return (left, right)
    }

    private func processConstant(_ graph: AudioEffectGraph, frameCount: Int, value: Float = 1) -> StereoSamples {
        let samples = [Float](repeating: value, count: frameCount)
        return process(graph, left: samples, right: samples)
    }
}

private final class SpatialGain: AudioSpatialEffect {
    let gain: Float
    var isReady: Bool { gain != 0 }

    init(_ gain: Float) { self.gain = gain }

    func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>, inputChannelCount: Int,
        outputLeft: UnsafeMutablePointer<Float>, outputRight: UnsafeMutablePointer<Float>, frameCount: Int
    ) -> Bool {
        guard isReady else { return false }
        for i in 0..<frameCount {
            outputLeft[i] = inputChannels[0]![i] * gain
            outputRight[i] = inputChannels[1]![i] * gain
        }
        return true
    }
}

private final class BundledRealtimeSpatialEffect: AudioSpatialEffect {
    let isReady = true
    private let processor: RealtimeAudioProcessor

    init(processor: RealtimeAudioProcessor) { self.processor = processor }

    func process(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>, inputChannelCount: Int,
        outputLeft: UnsafeMutablePointer<Float>, outputRight: UnsafeMutablePointer<Float>, frameCount: Int
    ) -> Bool {
        processor.process(
            inputChannels: inputChannels, inputChannelCount: inputChannelCount, inputOffset: 0, leftOutput: outputLeft,
            rightOutput: outputRight, frameCount: frameCount)
        return true
    }
}
