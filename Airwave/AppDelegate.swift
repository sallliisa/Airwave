import AppKit
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let windows = ApplicationWindows(settingsID: SettingsWindowPresenter.windowIdentifier)
    static var quitRequested = false
    private var systemTerminationRequested = false
    private var runtimeIsReady = false
    private var pendingOpen = false
    private var handled = Set<Delivery>()
    private let log = os.Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.southneuhof.Airwave", category: "LaunchRouting")

    private struct Delivery: Hashable {
        let id: AEEventID
        let reply: AEReturnID
        let transaction: AETransactionID
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        for id in [kAEOpenApplication, kAEReopenApplication] {
            NSAppleEventManager.shared().setEventHandler(
                self, andSelector: #selector(open(_:reply:)), forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(id)
            )
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !AudioCapturePolicy.current.isTestHost else { return }
        AudioRuntimeController.shared.refreshSystemAudioAccess()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !AudioCapturePolicy.current.isTestHost else { return }
        Self.windows.start()
        DeviceProfileRuntimeCoordinator.shared.launch()
        OutputDeviceDiscoveryCoordinator.shared.launch()
        runtimeIsReady = true
        if pendingOpen { presentWindow() }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(willPowerOff), name: NSWorkspace.willPowerOffNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        for id in [kAEOpenApplication, kAEReopenApplication] {
            NSAppleEventManager.shared().removeEventHandler(forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(id))
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        Self.windows.stop()
        AudioRuntimeController.shared.terminate()
    }

    func applicationWillResignActive(_ notification: Notification) {
        AudioRuntimeController.shared.applicationWillResignActive()
        Self.windows.willResignActive()
    }

    static func quit() {
        quitRequested = true
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.quitRequested || systemTerminationRequested {
            Self.quitRequested = false
            return .terminateNow
        }
        Self.windows.closeUserWindows()
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc private func open(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        let delivery = Delivery(id: event.eventID, reply: event.returnID, transaction: event.transactionID)
        guard handled.insert(delivery).inserted else { return }
        let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value ?? 0
        let sender = pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        let marker = event.eventID == AEEventID(kAEOpenApplication)
            && event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
        let login = marker || sender == "com.apple.loginwindow"
        log.info("event=\(event.eventID) sender=\(sender ?? "unresolved", privacy: .public) login=\(login) ready=\(self.runtimeIsReady)")
        guard !login else { return }
        if runtimeIsReady { presentWindow() }
        else { pendingOpen = true }
    }

    private func presentWindow() {
        if OnboardingViewModel.shared.isComplete {
            SettingsWindowPresenter.present(.settings)
        } else {
            OnboardingViewModel.shared.prepareForPresentation(.automaticFirstSetup)
            SettingsWindowPresenter.present(.setup)
        }
    }

    @objc private func willSleep() { AudioRuntimeController.shared.willSleep() }
    @objc private func didWake() { AudioRuntimeController.shared.didWake() }
    @objc private func willPowerOff() { systemTerminationRequested = true }
}
