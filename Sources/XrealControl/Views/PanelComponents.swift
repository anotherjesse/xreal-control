import SwiftUI

struct Card<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 12) { content }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity)
            .background {
                let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
                shape.fill(Color.white.opacity(scheme == .dark ? 0.095 : 0.78))
                    .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.09 : 0.5), lineWidth: 0.7))
                    .shadow(color: .black.opacity(0.055), radius: 2, y: 1)
            }
    }
}

struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .contentShape(Rectangle())
    }
}

struct CircleIcon: View {
    let symbol: String
    @State private var hover = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .medium))
            .frame(width: 29, height: 29)
            .background(.primary.opacity(hover ? 0.15 : 0.065), in: Circle())
            .onHover { hover = $0 }
    }
}

/// A stepped Control Center-style level bar, with keyboard and VoiceOver adjustment.
struct LevelBar: View {
    let title: String
    let symbol: String
    let value: Int?
    let range: ClosedRange<Int>
    let format: (Int) -> String
    let change: (Int) -> Void
    @State private var dragValue: Int?
    @State private var lastSent = Date.distantPast

    private var level: Int { dragValue ?? value ?? range.lowerBound }
    private var fraction: CGFloat { CGFloat(level - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound) }
    private var valueText: String { value == nil && dragValue == nil ? "—" : format(level) }

    private func step(by amount: Int) {
        let proposed = min(range.upperBound, max(range.lowerBound, level + amount))
        if proposed != value { change(proposed) }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(title).fontWeight(.semibold)
                Spacer()
                Text(verbatim: valueText)
                    .monospacedDigit().foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }

            GeometryReader { proxy in
                let height = proxy.size.height
                let travel = max(1, proxy.size.width - height)
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.13))
                    Capsule().fill(.white)
                        .frame(width: height + fraction * travel)
                        .shadow(color: .black.opacity(0.13), radius: 2, y: 1)
                        .overlay(alignment: .trailing) {
                            Capsule().fill(.black.opacity(0.17)).frame(width: 2, height: 11)
                                .padding(.trailing, 10).opacity(fraction > 0.05 ? 1 : 0)
                        }
                    Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(white: 0.28)).frame(width: height)
                }
                .clipShape(Capsule())
                .overlay(RoundedRectangle(cornerRadius: height / 2, style: .circular)
                    .strokeBorder(.black.opacity(0.075), lineWidth: 0.6))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { event in
                        let position = min(1, max(0, (event.location.x - height / 2) / travel))
                        let newValue = range.lowerBound + Int((position * CGFloat(range.count - 1)).rounded())
                        dragValue = newValue
                        if newValue != value && Date.now.timeIntervalSince(lastSent) >= 0.09 {
                            lastSent = .now
                            change(newValue)
                        }
                    }.onEnded { _ in
                        if let dragValue, dragValue != value { change(dragValue) }
                        dragValue = nil
                    })
            }
            .frame(height: 31)
            .focusable(interactions: .activate)
            .onKeyPress(.leftArrow) { step(by: -1); return .handled }
            .onKeyPress(.rightArrow) { step(by: 1); return .handled }
        }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(level) }, set: { change(Int($0.rounded())) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
                Text(title)
            }
            .accessibilityValue(valueText)
        }
    }
}

struct TintButton: View {
    let tint: LensTint
    let chosen: Bool
    let activate: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: activate) {
            HStack(spacing: 6) {
                Circle()
                    .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Circle().strokeBorder(.black.opacity(0.22), lineWidth: 0.6))
                    .frame(width: 15, height: 15)
                Text(tint.title).font(.system(size: 12, weight: chosen ? .semibold : .medium))
            }
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(chosen ? Color.accentColor.opacity(0.15) : Color.primary.opacity(hover ? 0.11 : 0.055), in: Capsule())
            .overlay(RoundedRectangle(cornerRadius: 16, style: .circular)
                .strokeBorder(chosen ? Color.accentColor : .clear, lineWidth: 1.5))
        }
        .buttonStyle(PressStyle())
        .onHover { hover = $0 }
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityLabel("\(tint.title) tint")
    }

    private var colors: [Color] {
        switch tint {
        case .clear: [.white, Color(white: 0.86)]
        case .medium: [Color(white: 0.7), Color(white: 0.34)]
        case .dark: [Color(white: 0.27), Color(white: 0.03)]
        }
    }
}

struct ModeButton: View {
    let mode: SpatialMode
    let chosen: Bool
    let busy: Bool
    let activate: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: activate) {
            VStack(spacing: 6) {
                ZStack {
                    if busy { ProgressView().controlSize(.small) }
                    else { Image(systemName: mode.symbol).font(.system(size: 17, weight: .medium)) }
                }
                .frame(width: 39, height: 39)
                .foregroundStyle(chosen ? Color.white : Color.primary)
                .background(chosen ? Color.accentColor : Color.primary.opacity(hover ? 0.15 : 0.075), in: Circle())
                Text(mode.title)
                    .font(.system(size: 11.5, weight: chosen ? .semibold : .medium))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PressStyle())
        .onHover { hover = $0 }
        .help(mode.help)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

struct RowTitle: View {
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 19)
            Text(title).fontWeight(.medium)
        }
    }
}

/// Hide the selector until the device has reported an actual strength.
/// Some 1S firmware has all four levels in its OSD but no host control.
struct DepthEffectRow: View {
    let effect: DepthEffect?
    let choose: (DepthEffect) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                RowTitle(title: "3D depth", symbol: "square.3.layers.3d")
                Spacer()
                if let effect {
                    Text(effect.title).foregroundStyle(.secondary)
                } else {
                    Text("Set on glasses")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .help("This firmware doesn’t report a depth level to your Mac.")
                }
            }
            if let effect {
                Picker("3D depth", selection: Binding(get: { effect }, set: { choose($0) })) {
                    ForEach(DepthEffect.allCases, id: \.self) { level in
                        Text(level.title).tag(level)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .help("Adjust the depth added by REAL 3D, from Soft to Furious.")
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Double-click X → Spatial Screen → 3D Effect")
                    Text(DepthEffect.allCases.map(\.title).joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 27)
            }
        }
    }
}
