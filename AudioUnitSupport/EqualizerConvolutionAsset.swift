import Foundation

nonisolated struct EqualizerConvolutionAsset: Equatable {
    static let maximumFileSize = 8 * 1_024 * 1_024, maximumTotalFileSize = 16 * 1_024 * 1_024
    let sourceLine: Int, filename: String
    let sampleRate: Double, channels: [[Float]]
    static func supports(filename: String) -> Bool {
        (filename as NSString).pathExtension.caseInsensitiveCompare("wav") == .orderedSame
    }
    static func decode(data: Data, filename: String, sourceLine: Int) throws -> Self {
        try requireEQ(supports(filename: filename) && data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WAVE".utf8),
                      "Convolution requires a WAV impulse response.")
        try requireEQ(data.count <= maximumFileSize, "Convolution impulse response exceeds 8 MiB.")
        let wav = try WAVLoader.load(data: data)
        return Self(sourceLine: sourceLine, filename: filename, sampleRate: wav.sampleRate, channels: wav.audioData)
    }
}
