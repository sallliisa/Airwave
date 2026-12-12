import Foundation

extension SpatialProcessor: RenderProcessor {
    typealias Layout = SpatialInputLayout
}

extension SpatialInputLayout {
    var downmix: RenderResources<SpatialProcessor>.Downmix? {
        if channelCount == 2 && layout.channels == [.FL, .FR] { return nil }
        return { input, output, stride, frames in
            StereoDownmixGains.downmix(input: input, channelCount: channelCount, speakers: layout.channels,
                                       output: output, channelStride: stride, frameCount: frames)
        }
    }
}
