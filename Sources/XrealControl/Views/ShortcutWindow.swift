import AppKit
import SwiftUI

@MainActor
final class ShortcutWindow: NSWindow {
    private let manager: ShortcutManager

    init(manager: ShortcutManager) {
        self.manager = manager
        let height = min(635, (NSScreen.main?.visibleFrame.height ?? 700) - 58)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 454, height: height),
                   styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        title = "Keyboard Shortcuts"
        isReleasedWhenClosed = false
        let view = ShortcutSettings(manager: manager) { [weak self] in self?.close() }
        contentView = NSHostingView(rootView: view)
        center()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, manager.recording != nil {
            manager.capture(event)
            return
        }
        super.sendEvent(event)
    }

    override func resignKey() {
        manager.cancelRecording()
        super.resignKey()
    }

    override func close() {
        manager.cancelRecording()
        super.close()
    }
}

struct ShortcutSettings: View {
    let manager: ShortcutManager
    var done: () -> Void
    @State private var reset = false

    private let groups: [[ShortcutAction]] = [
        [.panel, .brighter, .dimmer, .toggleTint, .cycleTint],
        [.fullSBS, .real3D, .follow, .recenter, .sideView, .ultraWide],
        [.stabilizer, .wearDetection, .mirroring],
    ]

    var body: some View {
        VStack(spacing: 13) {
            HStack(spacing: 12) {
                Image(systemName: "keyboard").font(.system(size: 20, weight: .medium))
                    .frame(width: 40, height: 40)
                    .foregroundStyle(.white).background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Global shortcuts").font(.headline)
                    Text("Use these keys in any app while XREAL Control is running.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("Global shortcuts", isOn: Binding(get: { manager.preferences.enabled },
                                                          set: { manager.setEnabled($0) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(groups, id: \.self) { actions in
                        VStack(spacing: 0) {
                            ForEach(actions, id: \.self) { action in
                                if action != actions.first { Divider().padding(.leading, 33) }
                                ShortcutRow(manager: manager, action: action)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 3)
                        .background(.background.opacity(0.62), in: RoundedRectangle(cornerRadius: 13))
                        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.095)))
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            Group {
                if let message = manager.message {
                    Text(message).foregroundStyle(.orange)
                } else if manager.recording != nil {
                    Text("Press a combination. Esc cancels and Delete clears the shortcut.")
                } else if !manager.unavailable.isEmpty {
                    Text("A marked shortcut is unavailable. Click it to choose another.").foregroundStyle(.orange)
                } else if !manager.preferences.enabled {
                    Text("Shortcuts are paused. You can still edit and save your keys.")
                } else {
                    Text("Click a shortcut to change it. Switch it off to keep the keys for later.")
                }
            }
            .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
            HStack {
                Button("Restore Defaults…") { manager.cancelRecording(); reset = true }
                    .alert("Restore default shortcuts?", isPresented: $reset) {
                        Button("Cancel", role: .cancel) {}
                        Button("Restore", role: .destructive) { manager.restoreDefaults() }
                    } message: { Text("This replaces your custom keyboard shortcuts.") }
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 18)
        .frame(width: 454, alignment: .top)
    }
}

private struct ShortcutRow: View {
    let manager: ShortcutManager
    let action: ShortcutAction
    private var binding: ShortcutBinding? { manager.preferences.bindings[action] }
    private var recording: Bool { manager.recording == action }
    private var key: String { recording ? "Type keys…" : binding?.chord.label ?? "Record" }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: action.symbol).font(.system(size: 14))
                .frame(width: 22).foregroundStyle(.secondary)
            Text(action.title)
            Spacer()
            if manager.unavailable.contains(action) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .help("macOS or another app is using this shortcut.")
            }
            Button {
                if recording { manager.cancelRecording() }
                else { manager.beginRecording(action) }
            } label: {
                Text(verbatim: key)
                    .font(.system(size: binding == nil || recording ? 11.5 : 13, weight: .medium))
                    .foregroundStyle(recording ? Color.white : binding == nil ? Color.secondary : Color.primary)
                    .lineLimit(1).minimumScaleFactor(0.85)
                    .frame(width: 88, height: 23)
                    .background(recording ? Color.accentColor : Color.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.085)))
            }
            .buttonStyle(PressStyle())
            .accessibilityLabel("Record shortcut for \(action.title)")
            .accessibilityValue(key)
            .contextMenu {
                Button("Clear Shortcut") { manager.clear(action) }.disabled(binding == nil)
            }
            Toggle("Enable \(action.title)", isOn: Binding(get: { binding?.enabled ?? false },
                                                          set: { manager.setEnabled($0, for: action) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(binding == nil)
        }
        .frame(height: 33)
    }
}
