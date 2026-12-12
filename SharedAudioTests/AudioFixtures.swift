import AVFoundation
import XCTest

// Interleaved PCM. Writing the sample bytes directly keeps the decoder under test independent.
func wave(_ samples: [Float], channels: UInt16 = 2, bits: UInt16 = 16, frames: Int? = nil) -> Data {
    let stride = channels * bits / 8
    let size = (frames ?? samples.count / Int(channels)) * Int(stride)
    var data = Data("RIFF".utf8)
    func append(_ value: some FixedWidthInteger) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    append(UInt32(36 + size))
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(bits == 32 ? 3 : 1))
    append(channels)
    append(UInt32(48_000))
    append(UInt32(48_000) * UInt32(stride))
    append(stride)
    append(bits)
    data.append(contentsOf: "data".utf8)
    append(UInt32(size))
    for sample in samples {
        switch bits {
        case 16: append(Int16(sample * 32_768))
        case 24: withUnsafeBytes(of: Int32(sample * 8_388_608).littleEndian) { data.append(contentsOf: $0.prefix(3)) }
        default: append(sample.bitPattern)
        }
    }
    data.append(Data(count: 44 + size - data.count))
    return data
}

func configure(_ unit: AUAudioUnit, sampleRate: Double = 48_000, inputFormat: AVAudioFormat? = nil) throws {
    let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
    try unit.inputBusses[0].setFormat(inputFormat ?? stereo)
    try unit.outputBusses[0].setFormat(stereo)
    unit.inputBusses[0].isEnabled = true
    unit.maximumFramesToRender = 2_048
    try unit.allocateRenderResources()
}

func render(_ unit: AUAudioUnit, channels: [[Float]], timestamp: Double = 0) throws -> (left: [Float], right: [Float]) {
    let frames = channels[0].count
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: unit.outputBusses[0].format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = buffer.frameCapacity
    var stamp = AudioTimeStamp()
    stamp.mFlags = .sampleTimeValid
    stamp.mSampleTime = timestamp
    var flags: AudioUnitRenderActionFlags = []
    let status = unit.renderBlock(&flags, &stamp, buffer.frameLength, 0, buffer.mutableAudioBufferList) {
        _, _, count, _, buffers in
        let input = UnsafeMutableAudioBufferListPointer(buffers)
        guard input.count == channels.count else { return kAudioUnitErr_InvalidPropertyValue }
        for (index, samples) in channels.enumerated() {
            guard samples.count == count, let data = input[index].mData else { return kAudioUnitErr_InvalidPropertyValue }
            data.assumingMemoryBound(to: Float.self).update(from: samples, count: samples.count)
        }
        return noErr
    }
    XCTAssertEqual(status, noErr)
    let output = try XCTUnwrap(buffer.floatChannelData)
    return (Array(UnsafeBufferPointer(start: output[0], count: frames)),
            Array(UnsafeBufferPointer(start: output[1], count: frames)))
}
