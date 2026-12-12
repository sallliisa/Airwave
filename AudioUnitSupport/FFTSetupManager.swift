import Accelerate
import Foundation
import os

nonisolated final class FFTSetupManager {
    static let shared = FFTSetupManager()

    private var setups: [vDSP_Length: FFTSetup] = [:]
    private let lock = NSLock()
    private init() {}

    deinit {
        for setup in setups.values { vDSP_destroy_fftsetup(setup) }
    }

    func getSetup(log2n: vDSP_Length) -> FFTSetup? {
        lock.withLock {
            if let setup = setups[log2n] { return setup }
            guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
                AirwaveLog.fft.error("Failed to create FFT setup for log2n=\(log2n)")
                return nil
            }
            setups[log2n] = setup
            return setup
        }
    }
}
