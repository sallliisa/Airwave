import Foundation
import AVFoundation

nonisolated struct WAVData {
    let sampleRate: Double
    let channelCount: Int
    let frameCount: Int
    let audioData: [[Float]]  // Array of channels, each containing samples
}

/// Metadata read from a WAV header without decoding samples.
nonisolated struct WAVHeaderInfo: Equatable {
    let channelCount: Int
    let sampleRate: Double
    let frameCount: Int
}

nonisolated enum WAVLoader {
    static let maximumFileSize = 64 * 1_024 * 1_024
    static let maximumChannelCount = 32
    static let maximumDuration = 0.5

    private static func checkedSize(of url: URL) throws -> Int {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maximumFileSize else { throw WAVError.fileTooLarge }
        return size
    }

    private static func validate(channels: Int, sampleRate: Double) throws {
        guard (1...maximumChannelCount).contains(channels) else { throw WAVError.invalidChannelCount(channels) }
        guard sampleRate.isFinite, (8_000...192_000).contains(sampleRate) else { throw WAVError.invalidSampleRate(sampleRate) }
    }

    static func headerInfo(from url: URL) throws -> WAVHeaderInfo {
        let fileSize = try checkedSize(of: url)
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw WAVError.fileReadError("Failed to open WAV file: \(error.localizedDescription)")
        }
        defer { try? handle.close() }

        func readExactly(_ count: Int, at offset: UInt64) throws -> Data {
            let bytes: Data?
            do {
                try handle.seek(toOffset: offset)
                bytes = try handle.read(upToCount: count)
            } catch {
                throw WAVError.fileReadError("Failed to read WAV header: \(error.localizedDescription)")
            }
            guard let bytes, bytes.count == count else { throw WAVError.fileReadError("WAV file ends inside its header.") }
            return bytes
        }

        let riff = try readExactly(12, at: 0)
        guard riff.starts(with: "RIFF".utf8), riff.suffix(4).elementsEqual("WAVE".utf8) else {
            throw WAVError.fileReadError("Not a WAV file.")
        }

        // Skip metadata chunks. Only the data size and the format's block alignment determine the frame count.
        var format: Data?
        var dataByteCount: Int?
        var offset: UInt64 = 12
        for _ in 0..<64 {
            let header = try readExactly(8, at: offset)
            let chunkID = String(decoding: header.prefix(4), as: UTF8.self)
            let chunkSize = UInt64(header.littleEndianUInt32(at: 4))
            if chunkID == "fmt ", format == nil {
                guard chunkSize >= 16 else {
                    throw WAVError.fileReadError("WAV header has an invalid format chunk.")
                }
                format = try readExactly(16, at: offset + 8)
            } else if chunkID == "data", dataByteCount == nil {
                guard chunkSize > 0 else {
                    throw WAVError.fileReadError("WAV data chunk has an invalid size.")
                }
                dataByteCount = Int(chunkSize)
            }
            if format != nil && dataByteCount != nil { break }
            offset += chunkSize + 8 + (chunkSize & 1)
            if fileSize > 0 && offset >= UInt64(fileSize) { break }
        }
        guard let format else {
            throw WAVError.fileReadError("WAV header is missing the format chunk.")
        }
        guard let dataByteCount else {
            throw WAVError.fileReadError("WAV header is missing the data chunk.")
        }
        let audioFormat = format.littleEndianUInt16(at: 0)
        guard [1, 3, 0xFFFE].contains(audioFormat) else { throw WAVError.unsupportedFormat }
        let channelCount = Int(format.littleEndianUInt16(at: 2))
        let sampleRate = Double(format.littleEndianUInt32(at: 4))
        try validate(channels: channelCount, sampleRate: sampleRate)
        let blockAlign = Int(format.littleEndianUInt16(at: 12))
        guard (1...(maximumChannelCount * 8)).contains(blockAlign) else {
            throw WAVError.fileReadError("WAV header has an invalid block alignment.")
        }
        let (frameCount, remainder) = dataByteCount.quotientAndRemainder(dividingBy: blockAlign)
        guard remainder == 0, frameCount > 0 else {
            throw WAVError.fileReadError("WAV data chunk has an invalid size.")
        }
        guard Double(frameCount) <= sampleRate * maximumDuration else {
            throw WAVError.tooManyFrames(frameCount)
        }
        return WAVHeaderInfo(channelCount: channelCount, sampleRate: sampleRate, frameCount: frameCount)
    }

    static func load(data: Data, checkHeader: Bool = false) throws -> WAVData {
        guard data.count <= maximumFileSize else { throw WAVError.fileTooLarge }
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file, options: .atomic)
        if checkHeader { _ = try headerInfo(from: file) }
        return try load(from: file)
    }

    static func load(from url: URL) throws -> WAVData {
        _ = try checkedSize(of: url)
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw WAVError.fileReadError("Failed to open WAV file: \(error.localizedDescription)")
        }

        let format = audioFile.processingFormat
        let channelCount = Int(format.channelCount)
        let sampleRate = format.sampleRate
        let frameCount = Int(audioFile.length)

        try validate(channels: channelCount, sampleRate: sampleRate)
        guard frameCount > 0 else { throw WAVError.emptyFile }
        guard Double(frameCount) <= sampleRate * maximumDuration,
              frameCount <= Int(AVAudioFrameCount.max) else {
            throw WAVError.tooManyFrames(frameCount)
        }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            throw WAVError.bufferAllocationFailed
        }

        do {
            try audioFile.read(into: buffer)
        } catch {
            throw WAVError.fileReadError("Failed to read audio data: \(error.localizedDescription)")
        }

        guard Int(buffer.frameLength) == frameCount else { throw WAVError.unexpectedFrameCount }
        guard let channels = buffer.floatChannelData else { throw WAVError.unsupportedFormat }
        let audioData = try (0..<channelCount).map { channel in
            let samples = UnsafeBufferPointer(start: channels[channel], count: frameCount)
            guard samples.allSatisfy(\.isFinite) else { throw WAVError.nonFiniteSample }
            return Array(samples)
        }
        return WAVData(sampleRate: sampleRate, channelCount: channelCount, frameCount: frameCount, audioData: audioData)
    }
}

private extension Data {
    nonisolated func littleEndianUInt16(at offset: Int) -> UInt16 {
        UInt16(littleEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) })
    }

    nonisolated func littleEndianUInt32(at offset: Int) -> UInt32 {
        UInt32(littleEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) })
    }
}

nonisolated enum WAVError: LocalizedError {
    case fileReadError(String)
    case invalidChannelCount(Int)
    case emptyFile
    case bufferAllocationFailed
    case unsupportedFormat
    case fileTooLarge
    case invalidSampleRate(Double)
    case tooManyFrames(Int)
    case unexpectedFrameCount
    case nonFiniteSample

    var errorDescription: String? {
        switch self {
        case .fileReadError(let detail): "WAV file read error: \(detail)"
        case .invalidChannelCount(let count): "Invalid channel count: \(count). WAV file must have at least 1 channel."
        case .emptyFile: "WAV file is empty (0 frames)"
        case .bufferAllocationFailed: "Failed to allocate audio buffer"
        case .unsupportedFormat: "Unsupported WAV format"
        case .fileTooLarge: "WAV file exceeds 64 MiB."
        case .invalidSampleRate(let rate): "Invalid WAV sample rate: \(rate)."
        case .tooManyFrames(let count): "WAV file is too long: \(count) frames."
        case .unexpectedFrameCount: "WAV file read returned an unexpected frame count."
        case .nonFiniteSample: "WAV file contains a non-finite sample."
        }
    }
}
