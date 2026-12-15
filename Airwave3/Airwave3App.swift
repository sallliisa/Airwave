import Combine
import os
import ServiceManagement
import SwiftUI

@main
@MainActor struct Airwave3App: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var delegate
    @ObservedObject private var shell = HostAppDelegate.launchState.shell
    var body: some Scene {
        MenuBarExtra(isInserted: Binding(get: { shell.showsMenuBar }, set: { visible in
            if shell.showsMenuBar != visible { Task { @MainActor in shell.showsMenuBar = visible } }
        })) {
            HostMenuPopover(host: delegate.host, shell: shell, openWindow: delegate.openWindow, quit: delegate.quit)
        } label: { Label("Airwave", image: "AirwaveMark").accessibilityIdentifier("hostMenu") }
        .menuBarExtraStyle(.window)
    }
}

@MainActor final class HostAppDelegate: NSObject, NSApplicationDelegate {
    private enum SpaceDeparture { case pending(ContinuousClock.Instant), away }
    static let launchState: (host: HostController, shell: ShellModel) = {
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if AudioCapturePolicy.current.isTestHost {
            let profile = environment["SYSTEM_AUDIO_HOST_TEST_PROFILE"].map { URL(filePath: $0) }
            let defaults = FixtureDefaults(file: profile?.appendingPathExtension("preferences"))
            defaults.set(false, forKey: "ProcessingEnabled")
            let testProfile = profile ?? FileManager.default.temporaryDirectory
                .appending(path: "system-audio-host-xctest-\(UUID()).plist")
            return (HostController(store: ProfileStore(url: testProfile), defaults: defaults),
                    ShellModel(defaults: defaults, loginItem: defaults,
                               initialSetupCompleted: environment["SYSTEM_AUDIO_HOST_TEST_SETUP"] != "pending"))
        }
#endif
        let preferences = UserDefaults.standard, store = ProfileStore(), migrationPresets = PresetMigrationStore()
        var migrationWarning: String?
        do {
            try LegacyAirwaveUpgrade.migrate(defaults: preferences, store: store, presetLibrary: migrationPresets) {
                try LegacyAirwaveUpgrade.installedSource(defaults: preferences)
            }
        } catch {
            migrationWarning = (error as? LegacyAirwaveUpgrade.Failure
                ?? .init(reason: "Your old settings are preserved. Reopen Airwave to retry.")).localizedDescription
            ShellModel.applyUpgradePreferences(to: preferences, completed: nil, showsMenuBar: nil)
        }
        let presets = LegacyAirwaveUpgrade.hasStagedPresets(defaults: preferences) ? migrationPresets : nil
        return (HostController(store: store, presetLibrary: presets, migrationWarning: migrationWarning),
                ShellModel(defaults: preferences, loginItem: SMAppService.mainApp, initialSetupCompleted: migrationWarning != nil))
    }()

    let host = launchState.host
    private var shell: ShellModel { Self.launchState.shell }
    private var departure: SpaceDeparture?
    private var launch = HostLaunch.starting, shouldQuit = false
    private(set) var settingsWindow: NSWindow?
    private var captureSubscription: AnyCancellable?
    private lazy var updates = HostUpdateManager { [weak self] in self?.shouldQuit = true }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let manager = NSAppleEventManager.shared()
        for event in HostLaunch.openEvents {
            manager.setEventHandler(self, andSelector: #selector(handleOpenEvent(_:reply:)),
                                    forEventClass: AEEventClass(kCoreEventClass), andEventID: event)
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowHidden), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged),
                                                          name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        updateActivationPolicy()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(sessionEnding), name: NSWorkspace.willPowerOffNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        shell.applyInitialLoginPreference()
        let checks = host.$captureCheck
        captureSubscription = checks.zip(checks.dropFirst()).sink { [weak self] previous, current in
            guard previous == .checking, current != .idle, current != .checking,
                  let window = self?.visibleSettingsWindow else { return }
            self?.front(window)
        }
        updates.start()
        if launch.finish() { present(.initial(shell.setupCompleted)) }
    }

    func applicationDidBecomeActive(_ notification: Notification) { shell.refreshLoginItem() }
    func applicationWillResignActive(_ notification: Notification) {
        let leaving = settingsWindow?.isKeyWindow == true && settingsWindow?.isMiniaturized == false
        departure = leaving ? .pending(.now + .milliseconds(500)) : nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if shouldQuit { return .terminateNow }
        if let event = NSAppleEventManager.shared().currentAppleEvent, event.eventClass == AEEventClass(kCoreEventClass),
           event.eventID == AEEventID(kAEQuitApplication), let reason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)),
           [kAEQuitAll, kAEShutDown, kAERestart, kAEReallyLogOut].contains(where: { OSType($0) == reason.enumCodeValue }) {
            shouldQuit = true
            return .terminateNow
        }
        NSApp.windows.filter { $0.isUserWindow || $0.isMenuBarPopover }.forEach { $0.close() }
        updateActivationPolicy(.accessory)
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        host.shutdown()
    }

    func openWindow(setup: Bool) {
        NSApp.windows.first(where: \.isMenuBarPopover)?.close()
        if setup { shell.showSetup() }
        present()
    }

    func quit() {
        shouldQuit = true
        NSApp.terminate(nil)
    }

    private var visibleSettingsWindow: NSWindow? {
        guard let settingsWindow, settingsWindow.isVisible, !settingsWindow.isMiniaturized else { return nil }
        return settingsWindow
    }
    @objc private func sessionEnding() { shouldQuit = true }
    @objc private func willSleep() { host.suspendForSleep() }
    @objc private func didWake() { host.resumeAfterWake() }
    @objc private func handleOpenEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value ?? 0
        let sender = pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        if launch.open(event, sender: sender) { present(.initial(shell.setupCompleted)) }
    }

    @objc private func activeSpaceChanged() {
        guard let window = visibleSettingsWindow else { departure = nil; return }
        switch departure {
        case .pending(let deadline) where deadline < .now: departure = nil
        case .pending where !window.isOnActiveSpace: departure = .away
        case .away where window.isOnActiveSpace: departure = nil
            front(window)
        default: break
        }
    }

    @objc private func windowHidden(_ notification: Notification) {
        if notification.object as? NSWindow === settingsWindow { departure = nil }
        if notification.name == NSWindow.willCloseNotification {
            Task { @MainActor in
                await Task.yield()
                updateActivationPolicy()
            }
        }
    }

    private func front(_ window: NSWindow) {
        updateActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.takeFocus()
        Task { @MainActor in
            await Task.yield()
            if window.isVisible, !window.isMiniaturized { window.takeFocus() }
        }
    }

    private func updateActivationPolicy(_ requested: NSApplication.ActivationPolicy? = nil) {
        let policy = requested ?? (NSApp.windows.contains(where: \.isUserWindow) ? .regular : .accessory)
        if NSApp.activationPolicy() != policy, !NSApp.setActivationPolicy(policy) {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "SystemAudioHost", category: "Windows")
                .error("Could not change the activation policy")
        }
    }

    private func present(_ page: ShellPage? = nil) {
        if let page { shell.page = page }
        if settingsWindow == nil {
            let content = HostWindow(host: host, shell: shell, updates: updates) { [weak self] in self?.quit() }
            let size = HostWindow.contentSize, window = NSWindow(hostTitle: "Airwave", size: size)
            window.appearance = NSAppearance(named: .darkAqua)
            window.isMovableByWindowBackground = true
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.contentViewController = NSHostingController(rootView: content)
            window.setContentSize(size)
            window.contentMinSize = size
            window.contentMaxSize = size
            window.center()
            if !AudioCapturePolicy.current.isTestHost { window.setFrameAutosaveName("SystemAudioHostWindow") }
            settingsWindow = window
        }
        if let window = settingsWindow { front(window) }
    }
}

extension NSWindow {
    convenience init(hostTitle: String, size: NSSize) {
        self.init(contentRect: NSRect(origin: .zero, size: size),
                  styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = hostTitle
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        backgroundColor = NSColor(HostAppearance.canvas)
        isReleasedWhenClosed = false
    }

    var isMenuBarPopover: Bool {
        let name = className.lowercased()
        return isVisible && (name.contains("menubar") || name.contains("popover"))
    }

    fileprivate var isUserWindow: Bool {
        (isVisible || isMiniaturized) && !isMenuBarPopover && canBecomeMain && styleMask.contains(.titled) && !title.isEmpty
    }

    fileprivate func takeFocus() {
        NSApp.activate(ignoringOtherApps: true)
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
    }
}

#if DEBUG
private final class FixtureDefaults: UserDefaults, HostLoginItem {
    private let file: URL?
    private let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    private var values: [String: Any]
    init(file: URL?) {
        self.file = file
        values = file.flatMap { try? PlistFile.dictionary(Data(contentsOf: $0)) } ?? [:]
        super.init(suiteName: nil)!
    }
    override func object(forKey defaultName: String) -> Any? { arguments[defaultName] ?? values[defaultName] }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func set(_ value: Any?, forKey defaultName: String) {
        values[defaultName] = value
        guard let file, let data = try? PlistFile.encode(values) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    private static let key = "Host.Fixture.LaunchAtLogin"
    var status: SMAppService.Status { bool(forKey: Self.key) ? .enabled : .notRegistered }
    func register() throws { set(true, forKey: Self.key) }
    func unregister() throws { set(false, forKey: Self.key) }
}
#endif
