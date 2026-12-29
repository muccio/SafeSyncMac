import AppKit
import SwiftUI

@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var appState: AppState?

    public init(appState: AppState) {
        self.appState = appState
    }

    /// Lazy allocation: allocates NSWindow ONLY when opened, and releases it on close to stay <40 MB idle RAM.
    public func showSettings() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let state = appState else { return }
        let hosting = NSHostingController(rootView: SettingsView(appState: state))
        let win = NSWindow(contentViewController: hosting)
        win.title = "SafeSyncMac — Impostazioni"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 700, height: 480))
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        self.window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}
