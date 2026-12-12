import AppKit
import Combine
import OSLog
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

@MainActor
final class HostWindowLifecycle: NSObject {
    static let settingsID = NSUserInterfaceItemIdentifier("com.southneuhof.SystemAudioHost.settings")
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SystemAudioHost", category: "Windows")

    private let focus = WindowFocus()

    func start() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(windowMiniaturized(_:)), name: NSWindow.didMiniaturizeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged),
                                                          name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        updateActivationPolicy()
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        focus.clear()
    }

    static func activationPolicy(windowIsOpen: Bool) -> NSApplication.ActivationPolicy {
        windowIsOpen ? .regular : .accessory
    }

    func updateActivationPolicy() {
        let policy = Self.activationPolicy(windowIsOpen: NSApp.windows.contains(where: Self.isUserWindow))
        apply(policy)
    }

    func front(_ window: NSWindow) {
        apply(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.takeFocus()
        Task { @MainActor [weak window] in
            await Task.yield()
            guard let window, window.isVisible, !window.isMiniaturized else { return }
            window.takeFocus()
        }
    }

    func closeMenuBarPopover() {
        NSApp.windows.first(where: \.isMenuBarPopover)?.close()
    }

    func closeUserWindows() {
        NSApp.windows.filter { Self.isUserWindow($0) || $0.isMenuBarPopover }.forEach { $0.close() }
        apply(.accessory)
    }

    func willResignActive() {
        guard let window = NSApp.keyWindow, window.identifier == Self.settingsID, !window.isMiniaturized else {
            return
        }
        focus.leaving(window)
    }

    @objc private func activeSpaceChanged() {
        if let window = focus.returningWindow(onActiveSpace: {
            $0.isVisible && !$0.isMiniaturized ? $0.isOnActiveSpace : nil
        }) {
            front(window)
        }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        windowMiniaturized(notification)
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.updateActivationPolicy()
        }
    }

    @objc private func windowMiniaturized(_ notification: Notification) {
        if let window = notification.object as? NSWindow { focus.invalidate(window) }
    }

    private func apply(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        if !NSApp.setActivationPolicy(policy) { Self.logger.error("Could not change the activation policy") }
    }

    private static func isUserWindow(_ window: NSWindow) -> Bool {
        guard window.isVisible || window.isMiniaturized, !window.isMenuBarPopover else { return false }
        return window.identifier == settingsID
            || (window.canBecomeMain && window.styleMask.contains(.titled) && !window.title.isEmpty)
    }
}
