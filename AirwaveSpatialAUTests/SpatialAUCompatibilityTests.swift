import AVFoundation
import XCTest

final class SpatialAUCompatibilityTests: AudioUnitTestCase {
    func testLegacySurroundDistinguishesLabeledAndDiscreteRearChannels() throws {
        let gains: [Float] = [0.125, 0.0625, 0.5, 0.25, 0.75, 0.125, 0.5]
        let impulse = try wave(gains.map { [$0, 0] })
        let desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0x4177_7370,
            componentManufacturer: 0x4177_7665, componentFlags: 0, componentFlagsMask: 0)
        for (tag, expected) in [(kAudioChannelLayoutTag_MPEG_5_1_A, Float(0.3125)), (kAudioChannelLayoutTag_DiscreteInOrder | 6, 0.40625)] {
            let unit = try AirwaveSpatialAudioUnit(componentDescription: desc, presetStore: .init(effect: "Spatial", root: root))
            unit.fullStateForDocument = ["AirwaveSpatial.presetName": "Legacy", "AirwaveSpatial.impulseResponse": impulse]
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
            try configure(unit, inputFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout))
            let input: [[Float]] = [[0], [0], [0], [0], [0.5], [0.25]]
            let output = try render(unit, channels: input)
            XCTAssertEqual(output.left[0], expected, accuracy: 0.00001)
            XCTAssertEqual(output.right[0], 0.25, accuracy: 0.00001)
        }
    }

    func testResamplingPreservesImpulseDelayAndGain() throws {
        var samples = [Float](repeating: 0, count: 4096)
        samples[1024] = 1
        for (from, to) in [(44_100.0, 48_000.0), (48_000.0, 44_100.0)] {
            let output = try Resampler.resampleHighQuality(input: samples, fromRate: from, toRate: to)
            let peak = try XCTUnwrap(output.indices.max { abs(output[$0]) < abs(output[$1]) })
            XCTAssertEqual(peak, Int((1024 * to / from).rounded()), accuracy: 1)
            XCTAssertEqual(output.reduce(0, +), 1, accuracy: 0.01)
        }
    }

    func testRejectsUnsafeImpulseResponses() throws {
        for samples: [Float] in [[.nan], Array(repeating: 0, count: 24_001)] {
            let data = try wave([samples, samples])
            XCTAssertThrowsError(try WAVLoader.load(data: data))
        }
    }
}
