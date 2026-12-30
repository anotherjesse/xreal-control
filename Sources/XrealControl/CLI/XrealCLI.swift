import AppKit
import Foundation

@MainActor
package enum XrealCLI {
    static let version = "1.2.0"
    static let help = """
    xreal — XREAL glasses and Mac display controls

    Usage: xreal [--json] COMMAND [VALUE]
    No command prints status. Omit a value to read the current setting.

    Glasses
      status                              Glasses and Mac display
      brightness 0…9|up|down
      tint clear|medium|dark|toggle|cycle
      mode follow|anchor|side-view|ultrawide|toggle
      recenter
      stabilizer on|off|toggle
      input 2d|sbs|real3d
      sbs on|off|toggle                    Full side-by-side input
      real3d on|off|toggle                 Convert 2D content to 3D
      depth soft|natural|enhanced|furious  Requires REAL 3D and a depth read
      size 35…130                          Virtual screen size in percent
      distance 1…10                       Metres, in steps of 0.1
      wear on|off|toggle                   Wear detection
      buttons on|off                       Physical frame buttons
      toggle follow|side-view|ultrawide    Run a spatial mode shortcut
      firmware                             Read glasses firmware version
      firmware-updates                     Open XREAL’s update page

    XREAL Eye camera (1280×720, 30 fps, no sound)
      eye photo [FILE.jpg]
      eye record [FILE.mp4] [--seconds N]  Control-C also stops and saves
      eye stream                           Raw HEVC on standard output

    Mac display
      display                             Current configuration
      mirror on|off|toggle
      resolutions                         Available desktop sizes
      resolution WIDTHxHEIGHT [hidpi|standard] [--keep]
      rates                               Available glasses refresh rates
      rate HZ|auto [--keep]
      display-settings                    Open Mac Display Settings

    A mirrored resolution changes the shared desktop. Resolution and rate
    changes revert in 15 seconds unless confirmed. Use --keep in scripts.

    Menu bar app
      panel | quit | login [on|off]
      shortcuts [edit|on|off|reset]       List, open editor, pause or reset
      shortcut ACTION [KEYS|on|off|clear]
      Example: xreal shortcut real3d ctrl+opt+cmd+d

    Options: --json, --help, --version
    """

    package static func run(_ arguments: [String]) async -> Int32 {
        let json = arguments.contains("--json")
        do {
            let options = try CLIArguments(arguments)
            let result = try await execute(options)
            // Standard output belongs to the video while streaming.
            if options.command != .eye(.stream) { print(try result.render(json: options.json)) }
            return 0
        } catch {
            let exitCode = (error as? CLIError)?.exitCode ?? 1
            let description = error.localizedDescription
            if json, let message = try? CLIOutput("", ["error": description, "exitCode": exitCode])
                .render(json: true, success: false) {
                print(message)
            } else {
                FileHandle.standardError.write(Data("xreal: \(description)\n".utf8))
            }
            return exitCode
        }
    }

    static func execute(_ options: CLIArguments, client: any GlassesClient = USBClient(),
                        displaySystem: any DisplaySystem = QuartzDisplays(),
                        notify: Bool = true) async throws -> CLIOutput {
        switch options.command {
        case .help: return CLIOutput(help, ["help": help])
        case .version: return CLIOutput(version, ["version": version])
        case .status:
            let update = try await client.perform(.refresh, previous: GlassesState())
            return .device(update.state, display: displaySystem.read())
        case let .device(field, command):
            do {
                let update = try await client.perform(command, previous: GlassesState())
                if notify, update.action != nil { DesktopBridge.post(.refresh) }
                return .device(update.state, field: field, action: update.action)
            } catch DeviceError.unsupported where field == .depth {
                throw CLIError.operation("Enable REAL 3D first. If the glasses don’t report depth, use Spatial Screen → 3D Effect on the frame.")
            }
        case let .display(request):
            let output = try DisplayCommands.run(request, keep: options.keep, controller: DisplayController(system: displaySystem))
            if notify {
                switch request {
                case .resolution, .rate, .mirror: DesktopBridge.post(.refresh)
                default: break
                }
            }
            return output
        case let .shortcuts(arguments):
            guard let defaults = UserDefaults(suiteName: DesktopBridge.bundleID) else {
                throw CLIError.operation("Couldn’t access the app’s shortcut preferences.")
            }
            return try ShortcutCommands.run(arguments, defaults: defaults)
        case let .eye(request):
            return try await EyeCommands.run(request)
        case let .desktop(command):
            return try await DesktopBridge.run(command)
        }
    }
}
