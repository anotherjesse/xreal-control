import AppKit
import Darwin

@MainActor
enum DisplayCommands {
    static func run(_ request: DisplayRequest, keep: Bool, controller: DisplayController,
                    interactive: Bool = isatty(STDIN_FILENO) != 0,
                    confirm: (@MainActor (String) -> Bool)? = nil) throws -> CLIOutput {
        controller.refresh()
        guard let display = controller.display else { throw DisplayFailure.unavailable }
        switch request {
        case .status:
            return .mac(display)
        case let .mirror(enabled):
            _ = try controller.setMirroring(to: enabled)
        case .resolutions:
            let screen = display.desktop
            let lines = screen.resolutions.map {
                ($0 == screen.current.resolution ? "* " : "  ") + "\($0.width)x\($0.height) " + ($0.hiDPI ? "hidpi" : "standard")
            }
            return CLIOutput(lines.joined(separator: "\n"),
                             ["resolutions": screen.resolutions.map(CLIOutput.size), "current": CLIOutput.size(screen.current.resolution),
                              "shared": display.mirrored])
        case .rates:
            let screen = display.glasses
            let lines = screen.rates.map { ($0 == screen.current ? "* " : "  ") + $0.frequency }
            return CLIOutput(lines.joined(separator: "\n"),
                             ["ratesHz": screen.rates.map { Double($0.milliHertz) / 1000 },
                              "currentHz": Double(screen.current.milliHertz) / 1000])
        case .resolution, .rate:
            let (mode, target) = try select(request, on: display)
            if mode != display[target].current {
                guard keep || interactive else {
                    throw CLIError.usage("Use --keep to apply a resolution or refresh rate without a terminal prompt.")
                }
                let previous = controller.confirm
                defer { controller.confirm = previous }
                func apply() throws {
                    guard try controller.apply(mode, for: target) else { throw CLIError.reverted }
                }
                if keep || confirm != nil {
                    controller.confirm = { summary in keep || confirm?(summary) == true }
                    try apply()
                } else {
                    try TerminalConfirmation.withInterrupts { cancel in
                        controller.confirm = { TerminalConfirmation.prompt($0, cancel: cancel) }
                        try apply()
                    }
                }
            }
        }
        guard let current = controller.display else { throw DisplayFailure.unavailable }
        return .mac(current)
    }

    static func select(_ request: DisplayRequest, on display: MacDisplay) throws -> (VideoMode, DisplayTarget) {
        switch request {
        case let .resolution(width, height, hiDPI):
            let options = display.desktop.resolutions.filter { $0.width == width && $0.height == height }
            let desired = hiDPI ?? display.desktop.current.resolution.hiDPI
            guard let size = options.first(where: { $0.hiDPI == desired }) ?? (hiDPI == nil ? options.first : nil),
                  let mode = display.desktop.mode(at: size) else {
                throw CLIError.operation("That desktop size isn’t available. Run xreal resolutions for the current list.")
            }
            return (mode, .desktop)
        case let .rate(milliHertz):
            guard let mode = display.glasses.rates.first(where: { $0.milliHertz == milliHertz }) else {
                throw CLIError.operation("That refresh rate isn’t available. Run xreal rates for the current list.")
            }
            return (mode, .glasses)
        default: throw DisplayFailure.configuration
        }
    }

}

enum TerminalConfirmation {
    /// Install the handlers before applying the mode and keep them until
    /// rollback is finished. A signal wakes poll even if sent while switching.
    static func withInterrupts(_ operation: (Int32) throws -> Void) rethrows {
        let cancel = Pipe()
        let handlers = [SIGINT, SIGTERM, SIGHUP].map { number in
            let previous = signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { try? cancel.fileHandleForWriting.write(contentsOf: Data([1])) }
            source.resume()
            return (source, number, previous)
        }
        defer {
            for (source, number, previous) in handlers {
                source.cancel()
                signal(number, previous)
            }
        }
        try operation(cancel.fileHandleForReading.fileDescriptor)
    }

    static func prompt(_ description: String, cancel: Int32) -> Bool {
        let text = "\(description). Keep this setting? Type y within 15 seconds [y/N] "
        do { try FileHandle.standardError.write(contentsOf: Data(text.utf8)) } catch { return false }
        return readAnswer(input: STDIN_FILENO, cancel: cancel, timeoutMS: 15_000)
    }

    static func readAnswer(input: Int32, cancel: Int32, timeoutMS: Int32) -> Bool {
        var fds = [input, cancel].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        guard poll(&fds, 2, timeoutMS) > 0, fds[1].revents == 0, fds[0].revents & Int16(POLLIN) != 0 else {
            return false
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let count = read(input, &bytes, bytes.count)
        guard count > 0 else { return false }
        let answer = String(decoding: bytes.prefix(count), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return answer == "y" || answer == "yes"
    }
}
