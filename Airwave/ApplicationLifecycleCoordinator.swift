import AppKit
import Foundation

@MainActor
final class ApplicationLifecycleCoordinator: NSObject {
    static let shared = ApplicationLifecycleCoordinator(
        application: NSApplication.shared
    )

    static let aboutWindowIdentifier = NSUserInterfaceItemIdentifier("com.southneuhof.Airwave.about")

    private let application: ApplicationLifecycleApplication
    private var quitRequested = false
    private var systemTerminationRequested = false
    private var appliedActivationPolicy: NSApplication.ActivationPolicy?
    private let focus = WindowFocus()
    private let focusWindowState: @MainActor (NSWindow) -> FocusWindowState
    private let activateApplication: @MainActor () -> Void
    private let restoreWindow: @MainActor (NSWindow) -> Void

    struct FocusWindowState {
        let isKeyWindow: Bool
        let isMiniaturized: Bool
        let isOnActiveSpace: Bool
    }

    init(
        application: ApplicationLifecycleApplication,
        observeWindows: Bool = true,
        focusWindowState: @escaping @MainActor (NSWindow) -> FocusWindowState = { window in
            FocusWindowState(
                isKeyWindow: window.isKeyWindow,
                isMiniaturized: window.isMiniaturized,
                isOnActiveSpace: window.isOnActiveSpace
            )
        },
        activateApplication: @escaping @MainActor () -> Void = {
            NSApp.activate(ignoringOtherApps: true)
        },
        restoreWindow: @escaping @MainActor (NSWindow) -> Void = { window in
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
        }
    ) {
        self.application = application
        self.focusWindowState = focusWindowState
        self.activateApplication = activateApplication
        self.restoreWindow = restoreWindow
        super.init()
        guard observeWindows else { return }
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleActiveSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
    }

    func prepareToPresentUserWindow() {
        apply(.regular)
    }

    func updateActivationPolicy() {
        apply(application.windows.contains(where: Self.isUserFacingWindow) ? .regular : .accessory)
    }

    func closeAllUserWindows() {
        application.windows.filter {
            Self.isUserFacingWindow($0) || $0.isMenuBarPopover
        }.forEach { $0.close() }
        apply(.accessory)
    }

    func requestExplicitQuit() {
        quitRequested = true
        application.terminate(nil)
    }

    func beginSystemTermination() {
        systemTerminationRequested = true
    }

    func beginUpdateRelaunchTermination() {
        quitRequested = true
    }

    func applicationWillResignActive() {
        if let window = focusTrackedWindow { focus.leaving(window) }
        else { focus.cancelUnconfirmedDeparture() }
    }

    @objc func handleActiveSpaceDidChange() {
        guard let window = focus.returningWindow(onActiveSpace: { window in
            let state = focusWindowState(window)
            return state.isMiniaturized ? nil : state.isOnActiveSpace
        }) else { return }
        prepareToPresentUserWindow()
        activateApplication()
        restoreWindow(window)
    }

    func handleTrackedWindowInvalidation(_ window: NSWindow) {
        focus.invalidate(window)
    }

    func terminationReply() -> NSApplication.TerminateReply {
        if quitRequested || systemTerminationRequested {
            quitRequested = false
            return .terminateNow
        }
        closeAllUserWindows()
        return .terminateCancel
    }

    private func apply(_ policy: NSApplication.ActivationPolicy) {
        guard appliedActivationPolicy != policy else { return }
        guard application.setActivationPolicy(policy) else {
            Logger.log("[Application] Could not apply \(policy == .regular ? "regular" : "accessory") activation policy")
            return
        }
        appliedActivationPolicy = policy
        Logger.log("[Application] Activation policy is \(policy == .regular ? "regular" : "accessory")")
    }

    static func isUserFacingWindow(_ window: NSWindow) -> Bool {
        guard window.isVisible || window.isMiniaturized else { return false }
        if window.identifier == SettingsWindowPresenter.windowIdentifier
            || window.identifier == aboutWindowIdentifier {
            return true
        }
        guard !window.isMenuBarPopover else { return false }
        return window.canBecomeMain && window.styleMask.contains(.titled) && !window.title.isEmpty
    }

    private var focusTrackedWindow: NSWindow? {
        application.windows.first { window in
            let isTracked = window.identifier == SettingsWindowPresenter.windowIdentifier
            let state = focusWindowState(window)
            return isTracked && state.isKeyWindow && !state.isMiniaturized
        }
    }

    @objc private func windowChanged(_ notification: Notification) {
        if let window = notification.object as? NSWindow { focus.invalidate(window) }
        guard notification.name == NSWindow.willCloseNotification else { return }
        Task { @MainActor in
            await Task.yield()
            updateActivationPolicy()
        }
    }
}
