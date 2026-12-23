import AppKit
import ServiceManagement

/// A short-lived CLI can refresh the running app or reveal its UI. No
/// hardware settings or command arguments travel in these notifications.
@MainActor
enum DesktopBridge {
    static let bundleID = "local.xreal.control"
    static let firmwarePage = URL(string: "https://www.xreal.com/ota/")
    static let displaySettings = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")

    enum Event: String, CaseIterable {
        case refresh, reloadShortcuts, showPanel, showShortcuts
        var name: Notification.Name { Notification.Name("local.xreal.control." + rawValue) }
    }

    static func post(_ event: Event) {
        DistributedNotificationCenter.default().postNotificationName(
            event.name, object: nil, userInfo: nil, deliverImmediately: true)
    }

    static func appURL() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let urls = [home.appendingPathComponent("Applications/XREAL Control.app"),
                    URL(fileURLWithPath: "/Applications/XREAL Control.app"),
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)]
        for case let url? in urls where Bundle(url: url)?.bundleIdentifier == bundleID {
            return url
        }
        throw CLIError.operation("Install XREAL Control.app in Applications to use this command.")
    }

    static func run(_ command: DesktopRequest) async throws -> CLIOutput {
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        switch command {
        case .panel, .shortcutEditor:
            let editor = command == .shortcutEditor
            if app != nil {
                post(editor ? .showShortcuts : .showPanel)
            } else {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.arguments = [editor ? "--shortcuts" : "--show"]
                _ = try await NSWorkspace.shared.openApplication(at: appURL(), configuration: configuration)
            }
            return CLIOutput(editor ? "Opening keyboard shortcuts." : "Opening XREAL Control.",
                             ["opened": editor ? "shortcuts" : "panel"])
        case .displaySettings:
            guard let url = displaySettings,
                  NSWorkspace.shared.open(url) else { throw CLIError.operation("Couldn’t open Displays in System Settings.") }
            return CLIOutput("Opening Mac Display Settings.", ["opened": "display-settings"])
        case .firmwareUpdates:
            guard let url = firmwarePage, NSWorkspace.shared.open(url) else {
                throw CLIError.operation("Couldn’t open XREAL’s firmware updates page.")
            }
            return CLIOutput("Opening XREAL’s firmware updates page.", ["opened": url.absoluteString])
        case .quit:
            if let app, !app.terminate() { throw CLIError.operation("Couldn’t quit XREAL Control.") }
            return CLIOutput(app == nil ? "XREAL Control is already closed." : "Quitting XREAL Control.",
                             ["quit": true])
        case let .login(enabled):
            // SMAppService.mainApp always refers to the calling bundle.
            // Ask the installed app binary in a short-lived non-UI process.
            guard let bundle = Bundle(url: try appURL()), let executable = bundle.executableURL,
                  let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                  Int(build) ?? 0 >= 4 else {
                throw CLIError.operation("Install XREAL Control 1.2 or later to manage Open at Login.")
            }
            let task = Process()
            let pipe = Pipe()
            task.executableURL = executable
            task.arguments = ["--login-item", enabled.map { $0 ? "on" : "off" } ?? "status"]
            task.standardOutput = pipe
            try task.run()
            let result = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let status = String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard task.terminationStatus == 0, !status.isEmpty else {
                throw CLIError.operation("Couldn’t read or update the app’s login item. Check System Settings → Login Items.")
            }
            return CLIOutput(status, ["login": status])
        }
    }

    static func loginItem(_ request: String) throws -> String {
        let service = SMAppService.mainApp
        switch request {
        case "on":
            if service.status != .enabled && service.status != .requiresApproval { try service.register() }
        case "off":
            if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
        case "status": break
        default: throw CLIError.usage("Unknown login item operation.")
        }
        switch service.status {
        case .enabled: return "on"
        case .requiresApproval: return "approval required in System Settings → Login Items"
        case .notRegistered: return "off"
        default: return "unavailable"
        }
    }
}
