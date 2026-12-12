import AVFoundation
import Foundation
import XCTest
@testable import Airwave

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

@MainActor
final class WAVLoaderBoundsTests: XCTestCase {
    func testIntegerWAVDecodesTheCorrectStereoFrames() throws {
        for bits: UInt16 in [16, 24] {
            let url = try writeRawPCM(bits: bits, frames: 1_001)
            defer { try? FileManager.default.removeItem(at: url) }
            let header = try WAVLoader.headerInfo(from: url)
            let full = try WAVLoader.load(from: url)
            XCTAssertEqual(header.frameCount, 1_001)
            XCTAssertEqual(full.frameCount, header.frameCount)
            XCTAssertEqual(full.channelCount, 2)
            XCTAssertEqual(full.audioData[0][0], bits == 16 ? 0.48828125 : 0.5, accuracy: 0.00001)
            XCTAssertEqual(full.audioData[1][0], 0)
        }
    }

    func testNonFiniteSamplesAreRejectedBeforeRendering() throws {
        let url = try writeWAV(gain: .nan)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try WAVLoader.load(from: url)) { error in
            guard case WAVError.nonFiniteSample = error else { return XCTFail("\(error)") }
        }
    }

    func testMalformedHeadersAreRejectedBeforeAllocation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var tooWide = stereoHeader(bits: 16, dataSize: 80)
        tooWide[22] = 40
        tooWide.append(Data(count: 80))
        for bytes in [tooWide, stereoHeader(bits: 16, dataSize: nil), Data("RIFF".utf8)] {
            try bytes.write(to: url)
            XCTAssertThrowsError(try WAVLoader.headerInfo(from: url))
        }
    }

    func testSparseOversizedFileFailsWithoutAllocation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        // Truncation grows a sparse file without allocating all its advertised sample data.
        let size = WAVLoader.maximumFileSize + 1
        try stereoHeader(bits: 32, dataSize: size - 44).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()

        XCTAssertThrowsError(try WAVLoader.load(from: url)) { error in
            guard case WAVError.fileTooLarge = error else { return XCTFail("expected fileTooLarge, got \(error)") }
        }
    }

    // Malformed Float32 fixtures retain their zero byte rate. Omit the data chunk when testing its absence.
    private func stereoHeader(bits: UInt16, dataSize: Int?) -> Data {
        let alignment = 2 * bits / 8
        var bytes = Data("RIFF".utf8)
        func append(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        append(UInt32(36 + (dataSize ?? 0)))
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(bits == 32 ? 3 : 1))
        append(UInt16(2))
        append(UInt32(48_000))
        append(bits == 32 ? UInt32(0) : UInt32(48_000) * UInt32(alignment))
        append(alignment)
        append(bits)
        if let dataSize {
            bytes.append(contentsOf: "data".utf8)
            append(UInt32(dataSize))
        }
        return bytes
    }

    // AVAudioFile can hang on integer layouts. Write interleaved PCM directly.
    private func writeRawPCM(bits: UInt16, frames: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        let dataSize = 2 * Int(bits) / 8 * frames
        var bytes = stereoHeader(bits: bits, dataSize: dataSize)
        let impulse: [UInt8] = bits == 16 ? [0x80, 0x3e] : [0, 0, 0x40]
        bytes.append(contentsOf: impulse)
        bytes.append(Data(count: dataSize - impulse.count))
        try bytes.write(to: url)
        return url
    }

    func testHeaderReadRejectsLongRenderAboveHalfSecond() throws {
        let url = try writeWAV(channels: 2, frames: 48_000)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try WAVLoader.headerInfo(from: url)) { error in
            guard case WAVError.tooManyFrames(48_000) = error else {
                return XCTFail("expected tooManyFrames, got \(error)")
            }
        }
        XCTAssertThrowsError(try WAVLoader.load(from: url))
    }

    func testHeaderReadCapKeepsBundledPresetsValid() throws {
        for name in ["NeutralSH1.0", "RoomSH1.0", "StageSH1.0"] {
            let url = try TestResources.hrir(name)
            let header = try WAVLoader.headerInfo(from: url)
            XCTAssertEqual(header.channelCount, 14)
            XCTAssertEqual(header.sampleRate, 48_000)
            XCTAssertLessThanOrEqual(Double(header.frameCount), header.sampleRate * WAVLoader.maximumDuration)
        }
    }
}

@MainActor
private func makeManager() -> (HRIRManager, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let manager = HRIRManager(
        presetsDirectory: root.appendingPathComponent("hrir"), startWatcher: false,
        bundledPresetCatalog: BundledPresetCatalog(hrirFiles: []))
    return (manager, root)
}

@MainActor
final class HRIRLibraryImportTests: XCTestCase {
    private func activate(manager: HRIRManager, preset: HRIRPreset, rate: Double, layout: InputLayout = .stereo) async
        -> HRIRActivationResult
    {
        await withCheckedContinuation { continuation in
            manager.activatePreset(preset, targetSampleRate: rate, inputLayout: layout) { result in
                continuation.resume(returning: result)
            }
        }
    }

    func testFailedConversionOrReplacementKeepsTheWorkingPresetAndAudio() async throws {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Curve.wav")
        try FileManager.default.copyItem(at: TestResources.hrir("NeutralSH1.0"), to: source)
        let first = await manager.importPresetsAsync([source], collisionPolicy: .reject)
        let preset = try XCTUnwrap(first.imported.first)
        let originalBytes = try Data(contentsOf: preset.fileURL)
        for rate in [48_000.0, 44_100.0] {
            let result = await activate(manager: manager, preset: preset, rate: rate)
            XCTAssertEqual(result, .success)
        }
        let failed = await activate(manager: manager, preset: preset, rate: 2_000_000)
        guard case .failure = failed else { return XCTFail("Expected the resampler to reject the requested rate") }
        XCTAssertEqual(manager.activePreset?.id, preset.id)
        XCTAssertTrue(manager.isConvolutionActive)

        try Data("broken".utf8).write(to: source)
        let replacement = await manager.importPresetsAsync([source], collisionPolicy: .replace)
        XCTAssertEqual(replacement.failures.count, 1)
        XCTAssertEqual(try Data(contentsOf: preset.fileURL), originalBytes)
        XCTAssertEqual(manager.activePreset?.id, preset.id)
        XCTAssertTrue(manager.isConvolutionActive)
    }

    func testSupersededImportCannotCommitTheSameFilename() async throws {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let older = try writeWAV(to: root.appendingPathComponent("old/Room.wav"), gain: 0.25)
        let newer = try writeWAV(to: root.appendingPathComponent("new/Room.wav"), gain: 0.75)

        // The queued replacement enters the main actor as soon as the first import suspends for file I/O.
        let replacement = Task { @MainActor in
            await manager.importPresetsAsync([newer], collisionPolicy: .replace)
        }
        let superseded = await manager.importPresetsAsync([older], collisionPolicy: .replace)
        let result = await replacement.value
        XCTAssertTrue(superseded.imported.isEmpty)
        let saved = try XCTUnwrap(result.imported.first)
        XCTAssertEqual(manager.presets, [saved])
        XCTAssertEqual(try Data(contentsOf: saved.fileURL), try Data(contentsOf: newer))
    }

    func testCancelledImportLeavesNoManagedFile() async throws {
        let (manager, root) = makeManager()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try writeWAV(to: root.appendingPathComponent("Curve.wav"))
        let task = Task { @MainActor in
            await manager.importPresetsAsync([source], collisionPolicy: .replace)
        }
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.imported.isEmpty)
        XCTAssertTrue(manager.presets.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("hrir/Curve.wav").path))
    }
}

@discardableResult
func writeWAV(
    to url: URL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav"),
    channels: Int = 2, frames: Int = 8, gain: Float = 0.5
) throws -> URL {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let layout = try XCTUnwrap(
        AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
    let format = try XCTUnwrap(
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout))
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    for channel in 0..<channels {
        let samples = try XCTUnwrap(buffer.floatChannelData)[channel]
        for frame in 0..<frames { samples[frame] = frame == 0 ? gain : 0 }
    }
    try file.write(from: buffer)
    return url
}
