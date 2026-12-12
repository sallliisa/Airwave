import Foundation

nonisolated struct AudioCapturePolicy {
    static let current = AudioCapturePolicy(environment: ProcessInfo.processInfo.environment)

    let isTestHost: Bool
    let allowsProcessTaps: Bool

    init(environment: [String: String]) {
#if DEBUG
        let hosted = ["XCTestConfigurationFilePath", "XCTestSessionIdentifier", "XCInjectBundleInto"]
            .contains { environment[$0] != nil }
        let fixture = environment["SYSTEM_AUDIO_HOST_TEST_PROFILE"] != nil
        isTestHost = hosted || fixture
        allowsProcessTaps = !fixture && (!hosted || environment["SYSTEM_AUDIO_HOST_LIVE"] == "1")
#else
        isTestHost = false
        allowsProcessTaps = true
#endif
    }
}
