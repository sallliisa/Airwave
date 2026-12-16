import AVFoundation

nonisolated struct WAVData {
    let sampleRate: Double, audioData: [[Float]]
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
                  header.suffix(4).elementsEqual("WAVE".utf8) else { throw WAVError("Unsupported WAV format") }
        }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        if requireWAV && file.fileFormat.streamDescription.pointee.mFormatID != kAudioFormatLinearPCM {
            throw WAVError("Unsupported WAV format")
        }
        let channels = Int(file.processingFormat.channelCount), rate = file.processingFormat.sampleRate
        guard (1...32).contains(channels) else { throw WAVError("Invalid channel count: \(channels). WAV file must have 1 to 32 channels.") }
        guard (8_000...192_000).contains(rate) else { throw WAVError("Invalid WAV sample rate: \(rate).") }
        guard file.length > 0 else { throw WAVError.emptyFile }
        guard Double(file.length) <= rate * 0.5 else { throw WAVError("WAV file is too long: \(file.length) frames.") }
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
        let frames = AVAudioFrameCount(file.length), format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw WAVError("Failed to allocate audio buffer")
        }
        try file.read(into: buffer)
        guard buffer.frameLength == frames else { throw WAVError("WAV file read returned an unexpected frame count.") }
        guard let channels = buffer.floatChannelData else { throw WAVError("Unsupported WAV format") }
        let audioData = try (0..<Int(format.channelCount)).map { channel in
            let samples = UnsafeBufferPointer(start: channels[channel], count: Int(frames))
            guard samples.allSatisfy(\.isFinite) else { throw WAVError("WAV file contains a non-finite sample.") }
            return Array(samples)
        }
        return WAVData(sampleRate: format.sampleRate, audioData: audioData)
    }
}

nonisolated struct WAVError: LocalizedError {
    static let emptyFile = WAVError("WAV file is empty (0 frames)")
    static let fileTooLarge = WAVError("WAV file exceeds 64 MiB.")
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
