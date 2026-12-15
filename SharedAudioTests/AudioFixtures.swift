import AVFoundation
import XCTest

class AudioUnitTestCase: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    override func setUpWithError() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func wave(_ channels: [[Float]]) throws -> Data {
        precondition(!channels.isEmpty && channels.allSatisfy { $0.count == channels[0].count })
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels.count)))
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(channels[0].count)))
        buffer.frameLength = buffer.frameCapacity
        for (i, samples) in channels.enumerated() { buffer.floatChannelData![i].update(from: samples, count: samples.count) }
        let url = root.appending(path: "test.wav")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        file.close()
        return try Data(contentsOf: url)
    }

    func configure(_ unit: AUAudioUnit, sampleRate: Double = 48_000, inputFormat: AVAudioFormat? = nil) throws {
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        try unit.inputBusses[0].setFormat(inputFormat ?? stereo)
        try unit.outputBusses[0].setFormat(stereo)
        unit.inputBusses[0].isEnabled = true
        unit.maximumFramesToRender = 4_096
        try unit.allocateRenderResources()
        addTeardownBlock { unit.deallocateRenderResources() }
    }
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
