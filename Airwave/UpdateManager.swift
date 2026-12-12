import Foundation
import Combine
import Sparkle

nonisolated enum UpdateState: Equatable {
    case idle
    case checking
    case current
    case available(version: String)
    case error(message: String)
}

@MainActor
final class UpdateManager: NSObject, ObservableObject {
    static let shared = UpdateManager()

    @Published private(set) var state: UpdateState = .idle

    let installedVersion: String

    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: !AudioCapturePolicy.current.isTestHost,
        updaterDelegate: self,
        userDriverDelegate: nil
    )

    private override init() {
        installedVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "Unknown"
        super.init()

        guard !AudioCapturePolicy.current.isTestHost else { return }
        _ = updaterController

        // Sparkle owns the 24-hour schedule. This extra information-only probe
        // guarantees a silent check on launch and never downloads an update.
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.checkSilently()
        }
    }

    var canCheckForUpdates: Bool {
        updaterController.updater.canCheckForUpdates
    }

    func checkForUpdates() {
        state = .checking
        updaterController.checkForUpdates(nil)
    }

    func presentAvailableUpdate() {
        updaterController.checkForUpdates(nil)
    }

    private func checkSilently() {
        guard updaterController.updater.canCheckForUpdates else { return }
        state = .checking
        updaterController.updater.checkForUpdateInformation()
    }
}

extension UpdateManager: SPUUpdaterDelegate {
    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        []
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        AppDelegate.quitRequested = true
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        state = .available(version: item.displayVersionString)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        state = .current
    }

    func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        guard let error = error as NSError? else { return }
        // Sparkle also reports a successful "no update" check as SUNoUpdateError.
        state = error.domain == SUSparkleErrorDomain && error.code == 1001
            ? .current : .error(message: error.localizedDescription)
    }
}
