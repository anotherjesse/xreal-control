import AppKit
import Observation

@MainActor @Observable
final class DisplayController {
    private let system: any DisplaySystem
    private(set) var display: MacDisplay?
    var panelHeightLimit: CGFloat = 800
    private(set) var isConfirming = false
    var feedback: ((String, String) -> Void)?
    var beforeConfirming: (() -> Void)?
    var confirm: @MainActor (String) -> Bool = DisplayController.askToKeep

    init(system: any DisplaySystem = QuartzDisplays()) {
        self.system = system
    }

    func refresh() { display = system.read() }

    func toggleMirroring(to requested: Bool? = nil) {
        do {
            let mirrored = try setMirroring(to: requested)
            feedback?("rectangle.on.rectangle", mirrored ? "Mirroring on" : "Extended desktop")
        } catch { report(error) }
    }

    func setMirroring(to requested: Bool?) throws -> Bool {
        guard !isConfirming else { throw DisplayFailure.configuration }
        refresh()
        guard let display else { throw DisplayFailure.unavailable }
        if requested == display.mirrored { return display.mirrored }
        guard let plan = display.mirrorChange else { throw DisplayFailure.mirror }
        try system.setMirroring(plan, on: display)
        refresh()
        guard self.display?.mirrored == plan.enabling else { throw DisplayFailure.configuration }
        return plan.enabling
    }

    func choose(_ newMode: VideoMode, for target: DisplayTarget) {
        do { _ = try apply(newMode, for: target) } catch { report(error) }
    }

    /// A true result means the requested mode is in effect. The CLI and
    /// the menu bar use the same verification and rollback path.
    func apply(_ newMode: VideoMode, for target: DisplayTarget) throws -> Bool {
        guard !isConfirming, let old = display,
              old[target].modes.contains(newMode) else { throw DisplayFailure.stale }
        if old[target].current == newMode { return true }
        isConfirming = true
        defer { isConfirming = false; refresh() }
        try system.setMode(newMode, for: target, on: old)
        refresh()
        guard let changed = display, changed.sameScreens(as: old) else { throw DisplayFailure.stale }
        guard changed.matches(newMode, for: target) else {
            try restore(old, replacing: changed)
            throw DisplayFailure.configuration
        }
        beforeConfirming?()
        let summary = switch target {
        case .desktop:
            (old.mirrored ? "Shared desktop" : "Glasses") + " at " + changed.desktop.current.resolution.label
        case .glasses:
            "Glasses at " + changed.glasses.current.frequency
        }
        if confirm(summary) { return true }
        try restore(old, replacing: changed)
        return false
    }

    private func restore(_ old: MacDisplay, replacing preview: MacDisplay) throws {
        // Leave a new hot-plug or an independent System Settings change alone.
        guard var current = system.read(), current.sameConfiguration(as: preview) else { return }
        do {
            // Quartz may also have adjusted the mirror follower. Restore the
            // source first, then restore the glasses only if still necessary.
            for target in [DisplayTarget.desktop, .glasses] where old[target].current != current[target].current {
                try system.setMode(old[target].current, for: target, on: current)
                guard let restored = system.read(), restored.sameScreens(as: old) else { throw DisplayFailure.restore }
                current = restored
            }
            guard current.sameConfiguration(as: old), current.desktopBounds == old.desktopBounds else {
                throw DisplayFailure.restore
            }
        } catch { throw DisplayFailure.restore }
    }

    private func report(_ error: Error) {
        refresh()
        feedback?("exclamationmark.triangle", error.localizedDescription)
    }

    private static func askToKeep(_ summary: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Keep this display setting?"
        let text = summary + "."
        alert.informativeText = "\(text) Reverting in 15 seconds."
        alert.addButton(withTitle: "Keep")
        alert.addButton(withTitle: "Revert").keyEquivalent = "\u{1b}"
        let deadline = Date.now.addingTimeInterval(15)
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak alert] _ in
            MainActor.assumeIsolated {
                guard let alert, alert.window == NSApp.modalWindow else { return }
                let seconds = Int(ceil(deadline.timeIntervalSinceNow))
                if seconds <= 0 { NSApp.abortModal() }
                else { alert.informativeText = "\(text) Reverting in \(seconds) seconds." }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
