import Foundation

extension SpatialProcessor: RenderProcessor {
    typealias Layout = SpatialInputLayout
}

extension SpatialInputLayout {
    var downmix: RenderResources<SpatialProcessor>.Downmix? {
        if channelCount == 2 && layout.channels == [.FL, .FR] { return nil }
        return { input, left, right, frames in
            StereoDownmixGains.downmix(
                inputChannels: input, inputChannelCount: channelCount, inputOffset: 0,
                inputSpeakers: layout.channels, outputLeft: left, outputRight: right, frameCount: frames
            )
        }
    }
}
