import AVFoundation
import Foundation
import XCTest

final class ConvolutionEngineTests: XCTestCase {
    func testPartialBlocksMatchDirectConvolutionWhenTheRightEarJoinsMidBlock() throws {
        let leftIR: [Float] = [0.1, -0.3, 0.2, 0, 0.03, -0.04, 1, -1, 0.7, 0.02, 0, 0.4, -0.01]
        let rightIR = Array(leftIR.reversed())
        let engine = try XCTUnwrap(StereoConvolutionEngine(leftEarHRIR: leftIR, rightEarHRIR: rightIR, blockSize: 8))
        let sizes = [3, 1, 17, 2, 1, 5, 32, 9]
        let input = (0..<sizes.reduce(0, +)).map { sin(Float($0) * 0.73) }
        func reference(_ kernel: [Float], at frame: Int) -> Float {
            (0...min(frame, kernel.count - 1)).reduce(0) { $0 + kernel[$1] * input[frame - $1] }
        }
        for _ in 0..<2 {
            engine.reset()
            var offset = 0
            for (index, size) in sizes.enumerated() {
                let renderRight = index % 2 == 1
                var left = [Float](repeating: .nan, count: size)
                var right = left
                input.withUnsafeBufferPointer { source in
                    right.withUnsafeMutableBufferPointer { dst in
                        engine.process(input: source.baseAddress! + offset, outputLeft: &left,
                                       outputRight: renderRight ? dst.baseAddress : nil, frames: size)
                    }
                }
                for i in 0..<size {
                    XCTAssertEqual(left[i], reference(leftIR, at: offset + i), accuracy: 1e-5)
                    if renderRight { XCTAssertEqual(right[i], reference(rightIR, at: offset + i), accuracy: 1e-5) }
                }
                offset += size
            }
        }
    }

    func testImpulsePreservesGainAndDelayAtSupportedRates() throws {
        for (fromRate, toRate) in [(44_100.0, 48_000.0), (48_000.0, 44_100.0), (88_200.0, 96_000.0), (96_000.0, 88_200.0)] {
            var input = [Float](repeating: 0, count: 4_096)
            input[1_024] = 1

            let output = try Resampler.resampleHighQuality(input: input, fromRate: fromRate, toRate: toRate)
            let expectedCount = Int(ceil(Double(input.count) * toRate / fromRate))
            let expectedPeak = Int((1_024 * toRate / fromRate).rounded())
            let peak = try XCTUnwrap(output.indices.max { abs(output[$0]) < abs(output[$1]) })

            XCTAssertEqual(output.count, expectedCount, accuracy: 1)
            XCTAssertEqual(peak, expectedPeak, accuracy: 1)
            XCTAssertEqual(output.reduce(0, +), 1, accuracy: 0.01)
        }
    }

    func testDownsamplingRejectsOutOfBandTone() throws {
        func convertedRMS(frequency: Double) throws -> Double {
            let input = (0..<24_000).map { Float(sin(2 * .pi * frequency * Double($0) / 96_000)) }
            let output = try Resampler.resampleHighQuality(input: input, fromRate: 96_000, toRate: 48_000)
            let settled = output.dropFirst(512).dropLast(512)
            return sqrt(settled.reduce(0) { $0 + Double($1 * $1) } / Double(settled.count))
        }

        let attenuation = 20 * log10(try convertedRMS(frequency: 30_000) / convertedRMS(frequency: 1_000))
        XCTAssertLessThan(attenuation, -40)
    }

    func testSingleSampleAndBounds() throws {
        let output = try Resampler.resampleHighQuality(input: [1], fromRate: 44_100, toRate: 48_000)
        XCTAssertFalse(output.isEmpty)
        XCTAssertTrue(output.allSatisfy(\.isFinite))
        XCTAssertThrowsError(
            try Resampler.resampleHighQuality(
                input: [Float](repeating: 0, count: Resampler.maximumOutputFrames), fromRate: 44_100, toRate: 96_000))
        for rate in [0.0, -1, .infinity] {
            XCTAssertThrowsError(try Resampler.resampleHighQuality(input: [1], fromRate: rate, toRate: 48_000))
            XCTAssertThrowsError(try Resampler.resampleHighQuality(input: [1], fromRate: 48_000, toRate: rate))
        }
    }

    func testResamplingAcceptsExactlyTheOutputLimit() throws {
        let samples = [Float](repeating: 0.1, count: 24_000)
        let result = try Resampler.resampleHighQuality(input: samples, fromRate: 48_000, toRate: 192_000)
        XCTAssertEqual(result.count, 96_000, accuracy: 2)
        XCTAssertThrowsError(try Resampler.resampleHighQuality(input: samples + [0], fromRate: 48_000, toRate: 192_000))
    }
}

final class WAVLoaderBoundsTests: XCTestCase {
    private let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    func testIntegerWAVDecodesTheCorrectStereoFrames() throws {
        for bits: UInt16 in [16, 24] {
            let expected: Float = bits == 16 ? 0.48828125 : 0.5
            try wave([expected, 0], bits: bits, frames: 1_001).write(to: url)
            let full = try WAVLoader.load(from: url, requireWAV: true)
            XCTAssertEqual(full.frameCount, 1_001)
            XCTAssertEqual(full.channelCount, 2)
            XCTAssertEqual(full.audioData[0][0], expected, accuracy: 0.00001)
            XCTAssertEqual(full.audioData[1][0], 0)
        }
    }

    func testNonFiniteSamplesAreRejectedBeforeRendering() throws {
        XCTAssertThrowsError(try WAVLoader.load(data: wave([.nan, 0], bits: 32))) { error in
            guard case WAVError.nonFiniteSample = error else { return XCTFail("\(error)") }
        }
    }

    func testMalformedHeadersAreRejectedBeforeAllocation() throws {
        let noDataChunk = wave([]).prefix(36)
        for bytes in [wave([], channels: 40, frames: 1), noDataChunk, Data("RIFF".utf8)] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try WAVLoader.open(url, requireWAV: true))
        }
    }

    func testSparseOversizedFileFailsBeforeDecoding() throws {
        try wave([0, 0]).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(WAVLoader.maximumFileSize + 1))
        try handle.close()
        XCTAssertThrowsError(try WAVLoader.load(from: url)) { error in
            guard case WAVError.fileTooLarge = error else { return XCTFail("\(error)") }
        }
    }

    func testHeaderReadRejectsLongRenderAboveHalfSecond() throws {
        try wave([], frames: 48_000).write(to: url)
        XCTAssertThrowsError(try WAVLoader.open(url, requireWAV: true)) { error in
            guard case WAVError.tooManyFrames(48_000) = error else { return XCTFail("\(error)") }
        }
    }
}
