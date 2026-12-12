import AppKit
import Combine
import ServiceManagement

enum ShellPage: Equatable { case setup, effects, mixer, settings }

@MainActor
protocol HostLoginItem: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: HostLoginItem {}

@MainActor
final class ShellModel: ObservableObject {
    @Published var page: ShellPage
    @Published private(set) var setupCompleted: Bool
    @Published var setupCheckpoint: HostSetupStep {
        didSet { defaults.set(setupCheckpoint.rawValue, forKey: Self.setupCheckpointKey) }
    }
    @Published private(set) var showsMenuBar: Bool
    @Published private(set) var launchesAtLogin = false
    @Published private(set) var loginItemError: String?

    private static let setupCompletedKey = "Host.Application.SetupCompleted"
    private static let setupCheckpointKey = "Host.Application.SetupCheckpoint"
    private static let menuBarKey = "Host.Application.ShowInMenuBar"
    private static let initialLoginPreferenceKey = "Host.Application.InitialLoginPreferenceApplied"

    private let defaults: UserDefaults
    private let loginItem: any HostLoginItem
    private var setupReturnPage: ShellPage = .effects

    init(defaults: UserDefaults, loginItem: any HostLoginItem, initialSetupCompleted: Bool = false) {
        self.defaults = defaults
        self.loginItem = loginItem
        let complete = defaults.object(forKey: Self.setupCompletedKey) == nil
            ? initialSetupCompleted
            : defaults.bool(forKey: Self.setupCompletedKey)
        setupCompleted = complete
        page = complete ? .effects : .setup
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
        showEffects()
    }

    func showEffects() {
        page = setupCompleted ? .effects : .setup
    }

    func setMenuBarVisible(_ value: Bool) {
        guard showsMenuBar != value else { return }
        showsMenuBar = value
        defaults.set(value, forKey: Self.menuBarKey)
    }

    static func applyUpgradePreferences(to defaults: UserDefaults, completed: Bool?, showsMenuBar: Bool?) {
        if let completed, defaults.object(forKey: setupCompletedKey) == nil {
            defaults.set(completed, forKey: setupCompletedKey)
        }
        if let showsMenuBar, defaults.object(forKey: menuBarKey) == nil {
            defaults.set(showsMenuBar, forKey: menuBarKey)
        }
        defaults.set(true, forKey: initialLoginPreferenceKey)
    }

    func applyInitialLoginPreference() {
        guard !defaults.bool(forKey: Self.initialLoginPreferenceKey) else { return }
        setLaunchAtLogin(true)
        if launchesAtLogin {
            defaults.set(true, forKey: Self.initialLoginPreferenceKey)
        }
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
        loginItemError = status == .requiresApproval
            ? "Allow Airwave under Login Items in System Settings."
            : nil
    }
}

enum HostOpenIntent: Equatable {
    case login
    case manual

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
    private enum Phase {
        case starting(pendingOpen: Bool)
        case running
    }

    private var phase = Phase.starting(pendingOpen: false)

    mutating func receive(_ intent: HostOpenIntent, setupComplete: Bool) -> ShellPage? {
        guard intent == .manual else { return nil }
        if case .starting = phase {
            phase = .starting(pendingOpen: true)
            return nil
        }
        return setupComplete ? .effects : .setup
    }

    mutating func finishLaunching(setupComplete: Bool) -> ShellPage? {
        guard case .starting(let pendingOpen) = phase else { return nil }
        phase = .running
        guard pendingOpen else { return nil }
        return receive(.manual, setupComplete: setupComplete)
    }
}

enum HostTermination {
    case explicit
    case sessionEnding
    case updateRelaunch

    static func isSystemQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication),
              let reason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else {
            return false
        }
        return [OSType(kAEQuitAll), OSType(kAEShutDown), OSType(kAERestart), OSType(kAEReallyLogOut)]
            .contains(reason.enumCodeValue)
    }

    static func reply(for reason: HostTermination?) -> NSApplication.TerminateReply {
        reason == nil ? .terminateCancel : .terminateNow
    }
}
