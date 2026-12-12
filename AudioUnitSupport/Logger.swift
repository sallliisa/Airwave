import os

nonisolated enum AirwaveLog {
    static let subsystem = "com.southneuhof.Airwave"
    static let fft = os.Logger(subsystem: subsystem, category: "FFT")
}
