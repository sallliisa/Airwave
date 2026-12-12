import AVFoundation

private final class RenderProbe {
    let unit: AirwaveSpatialAudioUnit
    let input, output: AVAudioPCMBuffer
    let render: AURenderBlock, pull: AURenderPullInputBlock
    var time = AudioTimeStamp()
    init(preset: URL?, rate: Double) throws {
        let description = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0x41777370,
                                                    componentManufacturer: 0x41777665, componentFlags: 0, componentFlagsMask: 0)
        let work = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let store = NativeUserPresetStore(effect: "Spatial", root: work)
        unit = try AirwaveSpatialAudioUnit(componentDescription: description, presetStore: store)
        if let preset { try unit.importPreset(from: preset) }
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        try unit.inputBusses[0].setFormat(format)
        try unit.outputBusses[0].setFormat(format)
        unit.maximumFramesToRender = 8192
        unit.inputBusses[0].isEnabled = true
        try unit.allocateRenderResources()
        input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: unit.maximumFramesToRender)!
        output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: unit.maximumFramesToRender)!
        let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
        pull = { _, _, frames, _, destination in
            let buffers = UnsafeMutableAudioBufferListPointer(destination)
            for channel in source.indices {
                let bytes = Int(frames) * Int(source[channel].mNumberChannels) * MemoryLayout<Float>.size
                memcpy(buffers[channel].mData!, source[channel].mData!, bytes)
            }
            return noErr
        }
        render = unit.renderBlock
        time.mFlags = .sampleTimeValid
    }
    deinit { unit.deallocateRenderResources() }
    func process(_ frames: Int) {
        var flags = AudioUnitRenderActionFlags()
        output.frameLength = UInt32(frames)
        precondition(render(&flags, &time, UInt32(frames), 0, output.mutableAudioBufferList, pull) == noErr)
        time.mSampleTime += Double(frames)
    }

    func verify(response: WAVData) {
        let schedule = [1, 63, 7, 128, 513, 1023, 8192]
        precondition(unit.latency == 0)
        let expectedTail = Double(response.frameCount - 1) / response.sampleRate
        precondition(abs(unit.tailTime - expectedTail) < 1 / response.sampleRate)
        for side in 0..<2 {
            unit.reset()
            let pair = side == 0 ? (0, 1) : (response.channelCount == 7 ? (1, 0) : (8, 7))
            var leftMagnitudes: [Float] = [], offset = 0
            var block = 0
            while offset < response.frameCount + 512 {
                let frames = schedule[block % schedule.count]
                input.frameLength = UInt32(frames)
                for buffer in UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList) {
                    memset(buffer.mData!, 0, Int(buffer.mDataByteSize))
                }
                if offset == 0 { input.floatChannelData![side][0] = 1 }
                process(frames)
                for (ear, channel) in [pair.0, pair.1].enumerated() {
                    let samples = output.floatChannelData![ear]
                    for i in 0..<frames {
                        let expected = offset + i < response.frameCount ? response.audioData[channel][offset + i] : 0
                        precondition(abs(samples[i] - expected) < 2e-5, "Impulse differs from WAV")
                        if side == 0 && ear == 0 { leftMagnitudes.append(abs(samples[i])) }
                    }
                }
                offset += frames
                block += 1
            }
            if let peak = leftMagnitudes.max(), peak > 0,
               let onset = leftMagnitudes.firstIndex(where: { $0 >= 0.01 * peak }),
               let peakFrame = leftMagnitudes.firstIndex(of: peak) {
                print(String(format: "Left impulse onset %d frames (%.3f ms), peak %d frames (%.3f ms)",
                             onset, Double(onset) * 1000 / response.sampleRate,
                             peakFrame, Double(peakFrame) * 1000 / response.sampleRate))
            }
        }
        unit.shouldBypassEffect = true
        unit.reset()
        input.frameLength = 1
        input.floatChannelData![0][0] = 0.25
        process(1)
        precondition(output.floatChannelData![0][0] == 0.25, "Bypass delayed the dry input")
    }
}

@main enum VerifySpatialRender {
    static func main() throws {
        for (index, path) in CommandLine.arguments.dropFirst().enumerated() {
            let url = URL(fileURLWithPath: path), wav = try WAVLoader.load(from: url)
            print("\(url.lastPathComponent), \(wav.sampleRate) Hz")
            let probe = try RenderProbe(preset: index == 0 ? nil : url, rate: wav.sampleRate)
            probe.verify(response: wav)
            print("Both input impulses matched both ears at zero added frames.")
            if wav.sampleRate == 48_000 {
                let rate = 44_100.0
                let channels = try wav.audioData.map {
                    try Resampler.resampleHighQuality(input: $0, fromRate: wav.sampleRate, toRate: rate)
                }
                let reference = WAVData(sampleRate: rate, audioData: channels)
                let converted = try RenderProbe(preset: index == 0 ? nil : url, rate: rate)
                print("Checking resampled response at 44100 Hz")
                converted.verify(response: reference)
            }
        }
    }
}
