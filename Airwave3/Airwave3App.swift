import AppKit
import Combine
import ServiceManagement
import SwiftUI

@main
@MainActor
struct Airwave3App: App {
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var delegate
    @ObservedObject private var shell = HostAppDelegate.environment.shell

    var body: some Scene {
        MenuBarExtra(isInserted: Binding(get: { shell.showsMenuBar }, set: { visible in
            Task { @MainActor in shell.setMenuBarVisible(visible) }
        })) {
            HostMenuPopover(
                host: delegate.host, shell: shell, openWindow: delegate.openWindow,
                openSetup: delegate.openSetup, quit: delegate.quit
            )
        } label: {
            Label("Airwave", image: "AirwaveMark")
                .accessibilityIdentifier("hostMenu")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class HostAppDelegate: NSObject, NSApplicationDelegate {
    static let environment = HostLaunchEnvironment()
    let host = environment.makeHost()

    private var shell: ShellModel { Self.environment.shell }
    static let settingsID = NSUserInterfaceItemIdentifier("com.southneuhof.SystemAudioHost.settings")
    private let windows = ApplicationWindows(settingsID: HostAppDelegate.settingsID)
    private var launchRouting = HostLaunchRouting()
    private var termination: HostTermination?
    private var settingsWindow: NSWindow?
    private var captureSubscription: AnyCancellable?
    private weak var captureRequestWindow: NSWindow?

    private lazy var updates = HostUpdateManager(onRelaunch: { [weak self] in
        self?.termination = .updateRelaunch
    })

    func applicationWillFinishLaunching(_ notification: Notification) {
        let manager = NSAppleEventManager.shared()
        for event in [kAEOpenApplication, kAEReopenApplication] {
            manager.setEventHandler(self, andSelector: #selector(handleOpenEvent(_:reply:)),
                                    forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(event))
        }
        windows.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(sessionEnding), name: NSWorkspace.willPowerOffNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)

        shell.applyInitialLoginPreference()
        trackCaptureWindow()
        updates.start()
        if let page = launchRouting.finishLaunching(setupComplete: shell.setupCompleted) { present(page) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        shell.refreshLoginItem()
    }

    func applicationWillResignActive(_ notification: Notification) {
        windows.willResignActive()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if HostTermination.isSystemQuit(NSAppleEventManager.shared().currentAppleEvent) {
            termination = .sessionEnding
        }
        let reply = HostTermination.reply(for: termination)
        if reply == .terminateCancel { windows.closeUserWindows() }
        return reply
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        windows.stop()
        host.shutdown()
    }

    func openWindow() {
        windows.closeMenuBarPopover()
        if let settingsWindow { windows.front(settingsWindow) }
        else { present(shell.page) }
    }

    func openSetup() {
        windows.closeMenuBarPopover()
        shell.showSetup()
        present(.setup)
    }

    func quit() {
        termination = .explicit
        NSApp.terminate(nil)
    }

    @objc private func sessionEnding() { termination = .sessionEnding }
    @objc private func willSleep() { host.suspendForSleep() }
    @objc private func didWake() { host.resumeAfterWake() }

    @objc private func handleOpenEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value ?? 0
        let sender = pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        guard let intent = HostOpenIntent(event: event, sender: sender) else { return }
        if let page = launchRouting.receive(intent, setupComplete: shell.setupCompleted) { present(page) }
    }

    private func present(_ page: ShellPage) {
        if page == .effects, settingsWindow?.isVisible != true {
            host.selectCurrentOutputForEditing()
        }
        shell.page = page
        if settingsWindow == nil {
            let content = HostWindow(host: host, shell: shell, updates: updates) { [weak self] in self?.quit() }
            let size = HostWindow.contentSize
            let window = NSWindow(hostTitle: "Airwave", size: size)
            window.identifier = Self.settingsID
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
        if let window = settingsWindow { windows.front(window) }
    }

    private func trackCaptureWindow() {
        captureSubscription = host.$captureCheck.sink { [weak self] status in
            guard let self else { return }
            switch status {
            case .checking:
                self.captureRequestWindow = self.settingsWindow
            case .verified, .failed:
                let window = self.captureRequestWindow
                self.captureRequestWindow = nil
                if let window, window.isVisible, !window.isMiniaturized { self.windows.front(window) }
            case .idle:
                self.captureRequestWindow = nil
            }
        }
    }
}

extension NSWindow {
    convenience init(hostTitle: String, size: NSSize) {
        self.init(contentRect: NSRect(origin: .zero, size: size),
                  styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                  backing: .buffered, defer: false)
        title = hostTitle
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        backgroundColor = NSColor(HostAppearance.canvas)
        isReleasedWhenClosed = false
    }
}

@MainActor
struct HostLaunchEnvironment {
    let makeHost: () -> HostController
    let shell: ShellModel

    init() {
#if DEBUG
        let environment = ProcessInfo.processInfo.environment
        let profile = environment["SYSTEM_AUDIO_HOST_TEST_PROFILE"].map { URL(filePath: $0) }
        if AudioCapturePolicy.current.isTestHost {
            let defaults = FixtureDefaults(file: profile?.appendingPathExtension("preferences"))
            defaults.set(false, forKey: "ProcessingEnabled")
            let testProfile = profile ?? FileManager.default.temporaryDirectory
                .appending(path: "system-audio-host-xctest-\(UUID()).plist")
            let store = ProfileStore(url: testProfile)
            let outputFixture = profile?.appendingPathExtension("outputs")
            let outputs = { () -> [OutputDevice] in
                let devices = SystemAudioRoute.availableOutputs()
                guard let outputFixture, let data = try? Data(contentsOf: outputFixture),
                      let fixture = try? PropertyListDecoder().decode([String: String].self, from: data) else {
                    return devices
                }
                return devices + fixture.map { uid, name in
                    OutputDevice(id: 0, uid: uid, name: name, sampleRate: 48_000)
                }
            }
            makeHost = { HostController(store: store, defaults: defaults, availableOutputs: outputs) }
            shell = ShellModel(
                defaults: defaults,
                loginItem: defaults,
                initialSetupCompleted: environment["SYSTEM_AUDIO_HOST_TEST_SETUP"] != "pending"
            )
            return
        }
#endif
        let preferences = UserDefaults.standard
        let store = ProfileStore()
        let migrationPresets = PresetMigrationStore()
        let migrationWarning: String?
        do {
            try LegacyAirwaveUpgrade.migrate(defaults: preferences, store: store, presetLibrary: migrationPresets) {
                try LegacyAirwaveUpgrade.installedSource(defaults: preferences)
            }
            migrationWarning = nil
        } catch {
            let failure = error as? LegacyAirwaveUpgrade.Failure
                ?? .init(reason: "Your old settings are preserved. Reopen Airwave to retry.")
            migrationWarning = failure.localizedDescription
            ShellModel.applyUpgradePreferences(to: preferences, completed: nil, showsMenuBar: nil)
        }
        let presets = LegacyAirwaveUpgrade.hasStagedPresets(defaults: preferences) ? migrationPresets : nil
        makeHost = { HostController(store: store, presetLibrary: presets, migrationWarning: migrationWarning) }
        shell = ShellModel(defaults: preferences, loginItem: SMAppService.mainApp,
                           initialSetupCompleted: migrationWarning != nil)
    }
}

#if DEBUG
private final class FixtureDefaults: UserDefaults {
    private let file: URL?
    private let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    private var values: [String: Any]

    init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let stored = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            values = stored
        } else {
            values = [:]
        }
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        arguments[defaultName] ?? values[defaultName]
    }

    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }

    override func bool(forKey defaultName: String) -> Bool {
        let value = object(forKey: defaultName)
        if let number = value as? NSNumber { return number.boolValue }
        return (value as? NSString)?.boolValue ?? false
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        values[defaultName] = value
        guard let file, let data = try? PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
}

extension FixtureDefaults: HostLoginItem {
    private static let key = "Host.Fixture.LaunchAtLogin"
    var status: SMAppService.Status { bool(forKey: Self.key) ? .enabled : .notRegistered }
    func register() throws { set(true, forKey: Self.key) }
    func unregister() throws { set(false, forKey: Self.key) }
}
#endif
