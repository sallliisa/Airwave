import AppKit
import Combine
import ServiceManagement

enum ShellPage: Equatable {
    case setup, mixer, effects, settings, outputChannels

    static let tabs: [(page: Self, title: String, icon: String, id: String)] = [
        (.mixer, "Mixer", "slider.vertical.3", "app-mixer"),
        (.effects, "Effects", "slider.horizontal.3", "effects"),
        (.settings, "Settings", "gearshape", "application-settings")
    ]
    static func initial(_ complete: Bool) -> Self { complete ? tabs[0].page : .setup }
    var selectedTab: Self { self == .outputChannels ? .settings : self }
}

nonisolated struct AudioCapturePolicy {
    static let current = AudioCapturePolicy(environment: ProcessInfo.processInfo.environment)
    let isTestHost, allowsProcessTaps: Bool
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

@MainActor protocol HostLoginItem: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: HostLoginItem {}

@MainActor final class ShellModel: ObservableObject {
    @Published var page: ShellPage
    @Published private(set) var setupCompleted: Bool
    @Published var setupCheckpoint: HostSetupStep {
        didSet { defaults.set(setupCheckpoint.rawValue, forKey: Self.setupCheckpointKey) }
    }
    @Published var showsMenuBar: Bool { didSet { defaults.set(showsMenuBar, forKey: Self.menuBarKey) } }
    @Published private(set) var launchesAtLogin = false
    @Published private(set) var loginItemError: String?
    private static let setupCompletedKey = "Host.Application.SetupCompleted"
    private static let setupCheckpointKey = "Host.Application.SetupCheckpoint"
    private static let menuBarKey = "Host.Application.ShowInMenuBar"
    private static let initialLoginPreferenceKey = "Host.Application.InitialLoginPreferenceApplied"
    private let defaults: UserDefaults, loginItem: any HostLoginItem
    private var setupReturnPage: ShellPage = .mixer
    init(defaults: UserDefaults, loginItem: any HostLoginItem, initialSetupCompleted: Bool = false) {
        self.defaults = defaults
        self.loginItem = loginItem
        let complete = defaults.object(forKey: Self.setupCompletedKey) == nil
            ? initialSetupCompleted : defaults.bool(forKey: Self.setupCompletedKey)
        setupCompleted = complete
        page = .initial(complete)
        setupCheckpoint = defaults.string(forKey: Self.setupCheckpointKey).flatMap(HostSetupStep.init(rawValue:)) ?? .welcome
        showsMenuBar = defaults.object(forKey: Self.menuBarKey) as? Bool ?? !complete
        refreshLoginItem()
    }

    func showSetup() {
        if setupCompleted, page != .setup {
            setupReturnPage = page.selectedTab
            setupCheckpoint = .welcome
        }
        page = .setup
    }

    func returnFromSetup() { if setupCompleted { page = setupReturnPage } }
    func finishSetup() {
        defaults.set(showsMenuBar, forKey: Self.menuBarKey)
        setupCompleted = true
        defaults.set(true, forKey: Self.setupCompletedKey)
        page = .mixer
    }

    static func applyUpgradePreferences(to defaults: UserDefaults, completed: Bool?, showsMenuBar: Bool?) {
        for (key, value) in [(setupCompletedKey, completed), (menuBarKey, showsMenuBar)] {
            if let value, defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: initialLoginPreferenceKey)
    }

    func applyInitialLoginPreference() {
        guard !defaults.bool(forKey: Self.initialLoginPreferenceKey) else { return }
        setLaunchAtLogin(true)
        if launchesAtLogin { defaults.set(true, forKey: Self.initialLoginPreferenceKey) }
    }

    func setLaunchAtLogin(_ enable: Bool) {
        refreshLoginItem()
        guard launchesAtLogin != enable else { return }
        let change = Result(catching: enable ? loginItem.register : loginItem.unregister)
        refreshLoginItem()
        if case .failure(let error) = change {
            loginItemError = "Could not change Launch at Login. \(error.localizedDescription)"
        }
    }

    func refreshLoginItem() {
        let status = loginItem.status
        launchesAtLogin = status == .enabled || status == .requiresApproval
        loginItemError = status == .requiresApproval ? "Allow Airwave under Login Items in System Settings." : nil
    }
}

enum HostLaunch {
    case starting, requested, running
    static let openEvents = [AEEventID(kAEOpenApplication), AEEventID(kAEReopenApplication)]

    mutating func open(_ event: NSAppleEventDescriptor, sender: String?) -> Bool {
        guard event.eventClass == AEEventClass(kCoreEventClass), Self.openEvents.contains(event.eventID),
              event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) == nil,
              sender != "com.apple.loginwindow" else { return false }
        if self == .running { return true }
        self = .requested
        return false
    }

    mutating func finish() -> Bool {
        defer { self = .running }
        return self == .requested
    }
}
