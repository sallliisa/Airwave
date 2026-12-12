import Foundation
import AVFoundation

nonisolated struct WAVData {
    let sampleRate: Double
    let audioData: [[Float]]
    var channelCount: Int { audioData.count }
    var frameCount: Int { audioData.first?.count ?? 0 }
}

nonisolated enum WAVLoader {
    static let maximumFileSize = 64 * 1_024 * 1_024

    static func open(_ url: URL, requireWAV: Bool = false) throws -> AVAudioFile {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maximumFileSize else { throw WAVError.fileTooLarge }
        if requireWAV {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let header = try handle.read(upToCount: 12), header.starts(with: "RIFF".utf8),
                  header.suffix(4).elementsEqual("WAVE".utf8) else { throw WAVError.unsupportedFormat }
        }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        if requireWAV && file.fileFormat.streamDescription.pointee.mFormatID != kAudioFormatLinearPCM {
            throw WAVError.unsupportedFormat
        }
        let channels = Int(file.processingFormat.channelCount)
        let rate = file.processingFormat.sampleRate
        guard (1...32).contains(channels) else { throw WAVError.invalidChannelCount(channels) }
        guard (8_000...192_000).contains(rate) else { throw WAVError.invalidSampleRate(rate) }
        guard file.length > 0 else { throw WAVError.emptyFile }
        guard Double(file.length) <= rate * 0.5 else { throw WAVError.tooManyFrames(Int(file.length)) }
        return file
    }

    static func load(data: Data, checkHeader: Bool = false) throws -> WAVData {
        guard data.count <= maximumFileSize else { throw WAVError.fileTooLarge }
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file, options: .atomic)
        return try load(from: file, requireWAV: checkHeader)
    }

    static func load(from url: URL, requireWAV: Bool = false) throws -> WAVData {
        let file = try open(url, requireWAV: requireWAV)
        let frames = AVAudioFrameCount(file.length)
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw WAVError.bufferAllocationFailed
        }
        try file.read(into: buffer)
        guard buffer.frameLength == frames else { throw WAVError.unexpectedFrameCount }
        guard let channels = buffer.floatChannelData else { throw WAVError.unsupportedFormat }
        let audioData = try (0..<Int(format.channelCount)).map { channel in
            let samples = UnsafeBufferPointer(start: channels[channel], count: Int(frames))
            guard samples.allSatisfy(\.isFinite) else { throw WAVError.nonFiniteSample }
            return Array(samples)
        }
        return WAVData(sampleRate: format.sampleRate, audioData: audioData)
    }
}

nonisolated enum WAVError: LocalizedError {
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
        case .invalidChannelCount(let count): "Invalid channel count: \(count). WAV file must have 1 to 32 channels."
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
