import Foundation
import Observation

@MainActor @Observable
final class ControlModel {
    private let client: any GlassesClient
    private let defaults: UserDefaults
    private(set) var connected = false
    private(set) var busy = false
    private(set) var state: GlassesState
    private(set) var failure: DeviceError?
    var feedback: ((String, String) -> Void)?
    private var queue: [DeviceCommand] = []
    private var executing: DeviceCommand?
    var offlineHint: String { (failure ?? .offline).localizedDescription }

    init(client: any GlassesClient = USBClient(), defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = defaults
        let saved = LensTint(rawValue: defaults.integer(forKey: "lastTint"))
        self.state = GlassesState(lastTint: saved == .medium ? .medium : .dark)
    }

    var pendingMode: SpatialMode? {
        if case let .set(.mode(mode)) = executing { return mode }
        return nil
    }

    func refresh() {
        guard !busy else { return }
        enqueue(.refresh)
    }

    func apply(_ change: Control) {
        guard connected else { return }
        enqueue(.set(change))
    }

    func shortcut(_ action: ShortcutAction) { enqueue(.shortcut(action)) }

    private func enqueue(_ command: DeviceCommand) {
        // Serialize reads and writes, including shortcuts pressed while a
        // popover refresh is in progress. Keep only the latest slider sample.
        switch (queue.last, command) {
        case (.set(.brightness), .set(.brightness)), (.set(.size), .set(.size)),
             (.set(.distance), .set(.distance)):
            queue.removeLast()
        default: break
        }
        guard queue.count < 20 else { return }
        queue.append(command)
        guard !busy else { return }
        busy = true
        Task { await drain() }
    }

    private func drain() async {
        defer { busy = false; executing = nil }
        while !queue.isEmpty {
            let command = queue.removeFirst()
            executing = command
            do {
                let update = try await client.perform(command, previous: state)
                if update.state.lastTint != state.lastTint {
                    defaults.set(update.state.lastTint.rawValue, forKey: "lastTint")
                }
                state = update.state
                connected = true
                failure = nil
                if let action = update.action {
                    if case .shortcut = command { feedback?(action.symbol, action.description) }
                    else if action == .recenter { feedback?(action.symbol, action.description) }
                }
            } catch {
                let error = error as? DeviceError ?? .offline
                failure = error
                if error.isConnectionFailure {
                    connected = false
                    state = GlassesState(lastTint: state.lastTint)
                    queue.removeAll()
                }
                if command != .refresh {
                    feedback?("exclamationmark.triangle", error == .offline ? "Glasses disconnected" : error.localizedDescription)
                }
            }
        }
    }
}

extension ControlModel {
    /// Pending controls preview immediately. A failed command falls back
    /// to the last confirmed state when removed from the queue.
    var preview: GlassesState {
        var result = state
        if case let .set(change) = executing { result.record(change) }
        for case let .set(change) in queue { result.record(change) }
        return result
    }
}
