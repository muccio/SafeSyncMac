import SwiftUI
import AppKit

@MainActor
public final class SafeSyncAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    public var appState: AppState?
    public var settingsController: SettingsWindowController?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private let sandboxDir: URL?

    public init(sandboxDir: URL? = nil) {
        self.sandboxDir = sandboxDir
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let state = AppState(sandboxDirectory: sandboxDir)
        let controller = SettingsWindowController(appState: state)
        self.appState = state
        self.settingsController = controller

        NSApp.servicesProvider = state.finderServices
        if !state.isTestSandbox {
            NSUpdateDynamicServices()
        }

        // Lightweight AppKit status item: SwiftUI MenuBarView & SettingsView are allocated LAZILY on click
        // to keep idle RAM well below 40 MB.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "externaldrive.badge.icloud",
                accessibilityDescription: "SafeSyncMac"
            )
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        self.statusItem = item
    }

    @objc private func togglePopover(_ sender: Any?) {
        if let pop = popover, pop.isShown {
            pop.performClose(sender)
            return
        }
        guard let state = appState,
              let controller = settingsController,
              let button = statusItem?.button else { return }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.delegate = self
        pop.contentViewController = NSHostingController(
            rootView: MenuBarView(appState: state) { [weak self] in
                self?.popover?.performClose(nil)
                controller.showSettings()
            }
        )
        self.popover = pop
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func popoverDidClose(_ notification: Notification) {
        popover?.contentViewController = nil
        popover = nil
    }

    /// Handles double-clicking `.cloudstub` files from Finder -> Hydrates with HUD + Cancel.
    public func application(_ application: NSApplication, open urls: [URL]) {
        guard let state = appState else { return }
        for url in urls where url.pathExtension == CloudStubManager.stubExtension {
            state.hydrateStubURL(url)
        }
    }
}

@main
enum SafeSyncMacMain {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        var sandboxDir: URL? = nil
        if let idx = args.firstIndex(of: "--test-sandbox"), idx + 1 < args.count {
            sandboxDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = SafeSyncAppDelegate(sandboxDir: sandboxDir)
        app.delegate = delegate
        app.run()
    }
}
