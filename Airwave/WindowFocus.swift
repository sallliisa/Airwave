import AppKit
import os

@MainActor
final class ApplicationWindows: NSObject {
    static let aboutID = NSUserInterfaceItemIdentifier("com.southneuhof.Airwave.about")
    let settingsID: NSUserInterfaceItemIdentifier

    init(settingsID: NSUserInterfaceItemIdentifier) {
        self.settingsID = settingsID
        super.init()
    }
    private static let logger = os.Logger(subsystem: Bundle.main.bundleIdentifier ?? "SystemAudioHost", category: "Windows")

    private weak var departing: NSWindow?
    private var timeout: Task<Void, Never>?

    private func clearDeparture() {
        timeout?.cancel()
        timeout = nil
        departing = nil
    }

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
        clearDeparture()
    }

    func updateActivationPolicy() {
        apply(NSApp.windows.contains(where: isUserWindow) ? .regular : .accessory)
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
        NSApp.windows.filter { isUserWindow($0) || $0.isMenuBarPopover }.forEach { $0.close() }
        apply(.accessory)
    }

    func willResignActive() {
        guard let window = NSApp.keyWindow, window.identifier == settingsID, !window.isMiniaturized else {
            if timeout != nil { clearDeparture() }
            return
        }
        clearDeparture()
        departing = window
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            self?.clearDeparture()
        }
    }

    @objc private func activeSpaceChanged() {
        guard let window = departing, window.isVisible, !window.isMiniaturized else {
            clearDeparture()
            return
        }
        if !window.isOnActiveSpace {
            timeout?.cancel()
            timeout = nil
        } else if timeout == nil {
            clearDeparture()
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
        if let window = notification.object as? NSWindow, window === departing { clearDeparture() }
    }

    func apply(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        if !NSApp.setActivationPolicy(policy) { Self.logger.error("Could not change the activation policy") }
    }

    private func isUserWindow(_ window: NSWindow) -> Bool {
        guard window.isVisible || window.isMiniaturized, !window.isMenuBarPopover else { return false }
        return window.identifier == settingsID || window.identifier == Self.aboutID
            || (window.canBecomeMain && window.styleMask.contains(.titled) && !window.title.isEmpty)
    }
}

extension NSWindow {
    var isMenuBarPopover: Bool {
        guard isVisible else { return false }
        let name = className.lowercased()
        return name.contains("menubar") || name.contains("popover")
    }

    func takeFocus() {
        NSApp.activate(ignoringOtherApps: true)
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
    }
}
