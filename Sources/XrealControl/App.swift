import AppKit
import ServiceManagement
import SwiftUI

@MainActor
package enum XrealControlApp {
    package static func main() {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--login-item" {
            do { print(try DesktopBridge.loginItem(args[2])) }
            catch { exit(1) }
            return
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = MenuBarApp()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class MenuBarApp: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let feedback = FeedbackPanel()
    private let registry = GlobalHotKeys()
    private let controls: ControlModel
    private let displays: DisplayController
    private let shortcuts: ShortcutManager
    private let demo: Bool
    private var shortcutWindow: ShortcutWindow?
    private var polling: Task<Void, Never>?
    private var screenUpdate: Task<Void, Never>?

    override init() {
        #if DEBUG
        if CommandLine.arguments.contains("--demo") || Bundle.main.bundleIdentifier == "local.xreal.preview" {
            let defaults = UserDefaults(suiteName: "XrealControl.Preview")!
            controls = ControlModel(client: PreviewGlasses(), defaults: defaults)
            displays = DisplayController(system: PreviewDisplays())
            shortcuts = ShortcutManager(registry: registry, defaults: defaults)
            demo = true
            super.init()
            return
        }
        #endif
        controls = ControlModel()
        displays = DisplayController()
        shortcuts = ShortcutManager(registry: registry)
        demo = false
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { return }
        let menu = NSMenu()
        let applicationMenu = NSMenu()
        let appItem = menu.addItem(withTitle: "XREAL Control", action: nil, keyEquivalent: "")
        appItem.submenu = applicationMenu
        applicationMenu.addItem(withTitle: "Keyboard Shortcuts…", action: #selector(showShortcuts),
                                keyEquivalent: ",").target = self
        applicationMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        applicationMenu.addItem(.separator())
        applicationMenu.addItem(withTitle: "Quit XREAL Control", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q")
        NSApp.mainMenu = menu
        let image = NSImage(systemSymbolName: "sunglasses", accessibilityDescription: "XREAL Control")?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        image?.isTemplate = true
        if let image { button.image = image } else { button.title = "XR" }
        button.toolTip = demo ? "XREAL Control Preview" : "XREAL Control"
        button.target = self
        button.action = #selector(togglePanel)
        item.isVisible = true
        popover.behavior = .transient
        popover.delegate = self
        let panel = ControlPanel(controls: controls, displays: displays, shortcuts: shortcuts,
                                 openShortcuts: { [weak self] in self?.showShortcuts() },
                                 startAtLogin: { [weak self] in self?.toggleLogin() }, demo: demo)
        let host = NSHostingController(rootView: panel)
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host

        registry.onPress = { [weak self] action in
            guard let self, !self.displays.isConfirming, self.shortcuts.recording == nil else { return }
            switch action {
            case .panel: self.togglePanel()
            case .mirroring: self.displays.toggleMirroring()
            default: self.controls.shortcut(action)
            }
        }
        controls.feedback = { [weak self] symbol, text in self?.feedback.show(symbol: symbol, text: text) }
        displays.feedback = controls.feedback
        displays.beforeConfirming = { [weak self] in self?.popover.performClose(nil) }

        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
        if !demo {
            for event in DesktopBridge.Event.allCases {
                DistributedNotificationCenter.default().addObserver(
                    self, selector: #selector(commandLineEvent(_:)), name: event.name, object: nil)
            }
        }
        displays.refresh()
        controls.refresh()
        if CommandLine.arguments.contains("--shortcuts") {
            showShortcuts()
        } else if demo || CommandLine.arguments.contains("--show") {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                togglePanel()
            }
        }
    }

    @objc private func commandLineEvent(_ note: Notification) {
        switch note.name {
        case DesktopBridge.Event.showPanel.name:
            if !popover.isShown && !displays.isConfirming { togglePanel() }
        case DesktopBridge.Event.showShortcuts.name:
            if !displays.isConfirming { showShortcuts() }
        case DesktopBridge.Event.reloadShortcuts.name:
            UserDefaults.standard.synchronize()
            shortcuts.reload()
        case DesktopBridge.Event.refresh.name:
            screenChanged()
        default: break
        }
    }

    @objc private func screenChanged() {
        screenUpdate?.cancel()
        screenUpdate = Task {
            do { try await Task.sleep(for: .milliseconds(550)) } catch { return }
            updatePanelHeight()
            displays.refresh()
            controls.refresh()
        }
    }

    private func updatePanelHeight() {
        guard let screen = popover.contentViewController?.view.window?.screen ?? item.button?.window?.screen ?? NSScreen.main
        else { return }
        displays.panelHeightLimit = max(180, screen.visibleFrame.height - 36)
    }

    @objc private func togglePanel() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = item.button {
            updatePanelHeight()
            displays.refresh()
            controls.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverDidShow(_ notification: Notification) {
        polling?.cancel()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.controls.refresh()
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        polling?.cancel()
        polling = nil
    }

    @objc private func showShortcuts() {
        popover.performClose(nil)
        let window = shortcutWindow ?? ShortcutWindow(manager: shortcuts)
        shortcutWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            feedback.show(symbol: "exclamationmark.triangle", text: "Couldn’t update Login Items. Check System Settings.")
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popover.isShown { togglePanel() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self)
        polling?.cancel()
        screenUpdate?.cancel()
        registry.stop()
    }
}
