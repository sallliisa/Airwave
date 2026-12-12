import AppKit
import Combine
import ServiceManagement

enum ShellPage: Equatable {
    case setup, effects, mixer, settings
    static func initial(_ complete: Bool) -> Self { complete ? .effects : .setup }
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
    private var setupReturnPage: ShellPage = .effects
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
            setupReturnPage = page
            setupCheckpoint = .welcome
        }
        page = .setup
    }

    func returnFromSetup() {
        if setupCompleted { page = setupReturnPage }
    }
    func finishSetup() {
        defaults.set(showsMenuBar, forKey: Self.menuBarKey)
        setupCompleted = true
        defaults.set(true, forKey: Self.setupCompletedKey)
        page = .effects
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
        do {
            if enable { try loginItem.register() }
            else { try loginItem.unregister() }
            refreshLoginItem()
        } catch {
            refreshLoginItem()
            loginItemError = "Could not change Launch at Login. \(error.localizedDescription)"
        }
    }

    func refreshLoginItem() {
        let status = loginItem.status
        launchesAtLogin = status == .enabled || status == .requiresApproval
        loginItemError = status == .requiresApproval ? "Allow Airwave under Login Items in System Settings." : nil
    }
}

enum HostOpenIntent: Equatable {
    case login, manual
    init?(event: NSAppleEventDescriptor, sender: String?) {
        guard event.eventClass == AEEventClass(kCoreEventClass),
              [AEEventID(kAEOpenApplication), AEEventID(kAEReopenApplication)].contains(event.eventID) else {
            return nil
        }
        let hasLoginMarker = event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
        self = hasLoginMarker || sender == "com.apple.loginwindow" ? .login : .manual
    }
}

struct HostLaunchRouting {
    private enum Phase { case starting, requested, running }
    private var phase = Phase.starting
    mutating func receive(_ intent: HostOpenIntent, setupComplete: Bool) -> ShellPage? {
        guard intent == .manual else { return nil }
        if phase == .running { return .initial(setupComplete) }
        phase = .requested
        return nil
    }

    mutating func finishLaunching(setupComplete: Bool) -> ShellPage? {
        defer { phase = .running }
        guard phase == .requested else { return nil }
        return .initial(setupComplete)
    }
}

enum HostTermination {
    case explicit, sessionEnding, updateRelaunch
    static func isSystemQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass), event.eventID == AEEventID(kAEQuitApplication),
              let reason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else { return false }
        return [OSType(kAEQuitAll), OSType(kAEShutDown), OSType(kAERestart), OSType(kAEReallyLogOut)]
            .contains(reason.enumCodeValue)
    }

    static func reply(for reason: HostTermination?) -> NSApplication.TerminateReply {
        reason == nil ? .terminateCancel : .terminateNow
    }
}
