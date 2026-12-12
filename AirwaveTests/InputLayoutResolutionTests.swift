import CoreAudio
import XCTest
@testable import Airwave

final class InputLayoutResolutionTests: XCTestCase {
    func testHeSuViMapsBySpeakerEvenWhenReordered() throws {
        let speakers: [VirtualSpeaker] = [.SR, .FL, .FR, .FC, .LFE, .SL, .BL, .BR, .TFL]
        func check(_ map: HRIRChannelMap, _ expected: [(Int, Int)]) throws {
            for (speaker, pair) in zip(speakers, expected) {
                let indices = try XCTUnwrap(map.getIndices(for: speaker))
                XCTAssertEqual(indices.leftEar, pair.0)
                XCTAssertEqual(indices.rightEar, pair.1)
            }
            XCTAssertNil(map.getIndices(for: .TFL))
        }
        try check(.hesuvi7Channel(speakers: speakers),
                  [(3, 2), (0, 1), (1, 0), (6, 6), (6, 6), (2, 3), (4, 5), (5, 4)])
        try check(.hesuvi14Channel(speakers: speakers),
                  [(10, 9), (0, 1), (8, 7), (6, 13), (6, 13), (2, 3), (4, 5), (12, 11)])
    }

    func testUnlabeledOutputsUseStandardOrderAndLabeledOutputsUseDeviceOrder() {
        func channels(_ count: Int, _ labels: [UInt32]? = nil) -> [VirtualSpeaker]? {
            guard case .supported(let layout) = InputLayoutResolver.resolve(
                channelLabels: labels, channelCount: count) else { return nil }
            return layout.channels
        }
        XCTAssertEqual(channels(2, [0, UInt32.max]), [.FL, .FR])
        XCTAssertEqual(channels(2, [302, 301]), [.FR, .FL])
        XCTAssertEqual(channels(4), [.FL, .FR, .BL, .BR])
        XCTAssertEqual(channels(6, [3, 1, 2, 4, 5, 6]), [.FC, .FL, .FR, .LFE, .SL, .SR])
        XCTAssertEqual(channels(8), InputLayout.surround71.channels)
        XCTAssertEqual(channels(12), InputLayout.atmos714.channels)
        XCTAssertNil(channels(4, [1, 2, 1, 2]))
        XCTAssertNil(channels(3, [1, 2, 999]))
        XCTAssertNil(channels(6, [1, 2]))
        XCTAssertNil(channels(1))
        XCTAssertNil(channels(17))
    }

    func testNativeReaderRejectsTruncatedLayout() {
        var description = AudioChannelDescription()
        XCTAssertNil(CoreAudioPlatformClient.NativeChannelLayoutReader.labelsFromDescriptions(
            count: 2, descriptions: &description, capacityBytes: MemoryLayout<AudioChannelDescription>.stride))
    }

    func testDownmixRespectsSpeakerOrderAndOmitsLFE() {
        func check(_ speakers: [VirtualSpeaker], _ samples: [Float], left: Float, right: Float) {
            var l = Float.nan, r = Float.nan
            samples.withUnsafeBufferPointer { buffer in
                let channels: [UnsafePointer<Float>?] = buffer.indices.map { buffer.baseAddress! + $0 }
                StereoDownmixGains.downmix(inputChannels: channels, inputChannelCount: channels.count, inputOffset: 0,
                                           inputSpeakers: speakers, outputLeft: &l, outputRight: &r, frameCount: 1)
            }
            XCTAssertEqual(l, left, accuracy: 1e-5)
            XCTAssertEqual(r, right, accuracy: 1e-5)
        }
        check([.FL, .FR], [1, 2], left: 1, right: 2)
        check([.FR, .FL], [1, 2], left: 1.414, right: 0.707)
        check([.FL, .FR, .FC, .LFE, .BL, .BR], [1, 2, 3, 40, 5, 6], left: 5.328, right: 6.535)
    }
}
