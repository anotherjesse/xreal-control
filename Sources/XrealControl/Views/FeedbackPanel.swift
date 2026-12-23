import SwiftUI

@MainActor
final class FeedbackPanel {
    private let panel: NSPanel = {
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: true)
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        return window
    }()
    private var dismissal: Task<Void, Never>?

    func show(symbol: String, text: String) {
        dismissal?.cancel()
        let screen = NSScreen.screens.first { $0.localizedName.localizedCaseInsensitiveContains("XREAL") }
            ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let content = NSHostingView(rootView:
            HStack(spacing: 9) {
                Image(systemName: symbol)
                Text(verbatim: text).lineLimit(3)
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.vertical, 12).padding(.horizontal, 18)
            .frame(maxWidth: 390)
            .fixedSize(horizontal: true, vertical: true)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        )
        let size = content.fittingSize
        panel.contentView = content
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 32,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        dismissal = Task {
            do { try await Task.sleep(for: .milliseconds(text.count > 30 ? 3300 : 1250)) } catch { return }
            panel.orderOut(nil)
        }
    }
}
