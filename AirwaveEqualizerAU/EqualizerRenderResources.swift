import Foundation

extension ParametricEqualizerState: RenderProcessor {
    typealias Layout = Void

    func process(input: UnsafePointer<Float>, channelStride: Int, leftOutput: UnsafeMutablePointer<Float>,
                 rightOutput: UnsafeMutablePointer<Float>, frameCount: Int) {
        process(inputLeft: input, inputRight: input + channelStride, leftOutput: leftOutput,
                rightOutput: rightOutput, frameCount: frameCount)
    }
}
