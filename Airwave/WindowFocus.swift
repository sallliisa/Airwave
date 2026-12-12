import AppKit

@MainActor
final class WindowFocus {
    private weak var departing: NSWindow?
    private var timeout: Task<Void, Never>?

    func leaving(_ window: NSWindow) {
        clear()
        departing = window
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            self?.clear()
        }
    }

    func cancelUnconfirmedDeparture() {
        if timeout != nil { clear() }
    }

    func invalidate(_ window: NSWindow) {
        if window === departing { clear() }
    }

    func clear() {
        timeout?.cancel()
        timeout = nil
        departing = nil
    }

    func returningWindow(onActiveSpace: (NSWindow) -> Bool?) -> NSWindow? {
        guard let window = departing, let isHere = onActiveSpace(window) else {
            clear()
            return nil
        }
        if !isHere {
            timeout?.cancel()
            timeout = nil
            return nil
        }
        guard timeout == nil else { return nil }
        clear()
        return window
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
