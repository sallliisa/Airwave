import AppKit
import os

extension HostAppDelegate {
    enum SpaceDeparture { case pending(ContinuousClock.Instant), away }
    func observeWindows() {
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(windowHidden), name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged),
                                                          name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        updateActivationPolicy()
    }

    var visibleSettingsWindow: NSWindow? {
        guard let settingsWindow, settingsWindow.isVisible, !settingsWindow.isMiniaturized else { return nil }
        return settingsWindow
    }

    func applicationWillResignActive(_ notification: Notification) {
        // Restore focus only for a Space switch just after resigning.
        let leaving = settingsWindow?.isKeyWindow == true && settingsWindow?.isMiniaturized == false
        departure = leaving ? .pending(.now + .milliseconds(500)) : nil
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

    func front(_ window: NSWindow) {
        updateActivationPolicy(.regular)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.takeFocus()
        Task { @MainActor in
            await Task.yield()
            if window.isVisible, !window.isMiniaturized { window.takeFocus() }
        }
    }

    func closeUserWindows() {
        NSApp.windows.filter { $0.isUserWindow || $0.isMenuBarPopover }.forEach { $0.close() }
        updateActivationPolicy(.accessory)
    }

    private func updateActivationPolicy(_ requested: NSApplication.ActivationPolicy? = nil) {
        let policy = requested ?? (NSApp.windows.contains(where: \.isUserWindow) ? .regular : .accessory)
        if NSApp.activationPolicy() != policy, !NSApp.setActivationPolicy(policy) {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "SystemAudioHost", category: "Windows")
                .error("Could not change the activation policy")
        }
    }
}

extension NSWindow {
    var isMenuBarPopover: Bool {
        let name = className.lowercased()
        return isVisible && (name.contains("menubar") || name.contains("popover"))
    }

    fileprivate var isUserWindow: Bool {
        (isVisible || isMiniaturized) && !isMenuBarPopover &&
            (identifier == HostAppDelegate.settingsID || (canBecomeMain && styleMask.contains(.titled) && !title.isEmpty))
    }

    fileprivate func takeFocus() {
        NSApp.activate(ignoringOtherApps: true)
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
    }
}
