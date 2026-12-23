import ServiceManagement
import SwiftUI

struct ControlPanel: View {
    let controls: ControlModel
    let displays: DisplayController
    let shortcuts: ShortcutManager
    var openShortcuts: () -> Void
    var startAtLogin: () -> Void
    var demo = false

    @Environment(\.colorScheme) private var scheme
    @State var more = false
    private var state: GlassesState { controls.preview }

    var body: some View {
        ViewThatFits(in: .vertical) {
            contents.fixedSize(horizontal: false, vertical: true)
            ScrollView { contents }
                .frame(height: displays.panelHeightLimit)
        }
        .frame(width: 358)
        .frame(maxHeight: displays.panelHeightLimit)
        .fixedSize(horizontal: false, vertical: true)
        .background((scheme == .dark ? Color(red: 0.08, green: 0.09, blue: 0.12) :
                        Color(red: 0.88, green: 0.90, blue: 0.94)).opacity(0.64))
        .onChange(of: controls.connected) { _, connected in
            if !connected { more = false }
        }
        .onDisappear { more = false }
    }

    private var contents: some View {
        VStack(spacing: 10) {
            header.padding(.horizontal, 5).padding(.vertical, 4)
            if !controls.connected {
                offline
            } else if more {
                otherControls
            } else {
                light
                spatial
            }
            if !more, let display = displays.display {
                DisplayCard(display: display, controller: displays)
            }
            footer.padding(.horizontal, 5).padding(.vertical, 3)
        }
        .font(.system(size: 13))
        .padding(12)
    }

    private var header: some View {
        HStack(spacing: 10) {
            GlassesArtwork(tint: state.tint ?? .dark)
                .frame(width: 56, height: 30)
                .shadow(color: .black.opacity(0.14), radius: 1, y: 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(controls.connected ? state.name : displays.display?.name ?? "XREAL Control")
                    .font(.system(size: 16, weight: .semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(controls.connected ? Color.green : Color.secondary).frame(width: 7, height: 7)
                    Text(demo ? "Preview" : controls.connected ? "Connected" : controls.busy ? "Connecting…" : "Disconnected")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
            .help(state.firmware.isEmpty ? "" : "Firmware \(state.firmware)")
            Spacer()
            Button {
                controls.refresh()
                displays.refresh()
            } label: { CircleIcon(symbol: "arrow.clockwise") }
            .buttonStyle(PressStyle()).accessibilityLabel("Refresh").help("Refresh controls")
            .focusEffectDisabled(!NSApp.isFullKeyboardAccessEnabled)
            Menu {
                Button("Keyboard Shortcuts…", action: openShortcuts)
                Button("Mac Display Settings…") { Self.openDisplaySettings() }
                if !demo {
                    let login = SMAppService.mainApp.status
                    Button(action: startAtLogin) {
                        if login == .enabled { Label("Open at Login", systemImage: "checkmark") }
                        else { Text(login == .requiresApproval ? "Review Login Item…" : "Open at Login") }
                    }
                }
                Divider()
                if !state.firmware.isEmpty {
                    Text("Firmware \(state.firmware)")
                    if !demo, let updates = DesktopBridge.firmwarePage {
                        Button("XREAL Firmware Updates…") { NSWorkspace.shared.open(updates) }
                    }
                    Divider()
                }
                Button("Quit XREAL Control") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: { CircleIcon(symbol: "ellipsis") }
            .fixedSize().menuStyle(.borderlessButton).menuIndicator(.hidden)
            .accessibilityLabel("App menu").help("Settings and Quit")
        }
    }

    static func openDisplaySettings() {
        if let url = DesktopBridge.displaySettings {
            NSWorkspace.shared.open(url)
        }
    }

    private var light: some View {
        Card {
            LevelBar(title: "Brightness", symbol: "sun.max.fill", value: state.brightness,
                     range: Control.brightnessRange, format: { "\($0) / 9" }) {
                controls.apply(.brightness($0))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Lens tint").fontWeight(.semibold)
                HStack(spacing: 6) {
                    ForEach(LensTint.allCases, id: \.self) { level in
                        TintButton(tint: level, chosen: state.tint == level) {
                            controls.apply(.tint(level))
                        }
                    }
                }
            }
        }
    }

    private var spatial: some View {
        Card {
            HStack(spacing: 6) {
                Text("Spatial mode").fontWeight(.semibold)
                if !state.modeIsLive {
                    if state.mode != nil {
                        Text("Last set").font(.caption).foregroundStyle(.secondary)
                    }
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                        .help("This firmware only reports UltraWide. Other modes show your last choice in this app.")
                        .accessibilityLabel("Other modes show your last choice in this app.")
                }
                Spacer()
                Button { controls.apply(.recenter) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "scope")
                        Text("Recenter")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(.primary.opacity(0.075), in: Capsule())
                }
                .buttonStyle(PressStyle())
                .help("Recenter the screen " + (shortcuts.label(for: .recenter) ?? ""))
            }
            HStack(spacing: 3) {
                ForEach([SpatialMode.follow, .anchor, .sideView, .ultraWide], id: \.self) { mode in
                    ModeButton(mode: mode, chosen: state.mode == mode, busy: controls.pendingMode == mode) {
                        controls.apply(.mode(mode))
                    }
                }
            }
            .disabled(controls.pendingMode != nil)
            Divider()
            featureRow(.stabilizer)
            inputRow(.fullSBS, shortcut: .fullSBS)
                .help("Show side-by-side content. Replaces REAL 3D. Turn off for normal 2D.")
            inputRow(.real3D, shortcut: .real3D)
                .help("Convert ordinary 2D content to 3D on the glasses. Replaces Full SBS. Turn off for normal 2D.")
            if state.inputMode == .real3D && controls.state.inputMode == .real3D {
                DepthEffectRow(effect: state.depthEffect) { controls.apply(.depthEffect($0)) }
            }
        }
    }

    @ViewBuilder private var otherControls: some View {
        Card {
            LevelBar(title: "Screen size", symbol: "arrow.up.left.and.arrow.down.right",
                     value: state.screenSize, range: Control.sizeRange, format: { "\($0)%" }) {
                controls.apply(.size($0))
            }
            LevelBar(title: "Screen distance", symbol: "square.stack.3d.up", value: state.distance,
                     range: Control.distanceRange, format: { "\($0 / 10).\($0 % 10) m" }) {
                controls.apply(.distance($0))
            }
        }
        Card {
            featureRow(.wearDetection)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    RowTitle(title: "Frame buttons", symbol: Feature.frameButtons.symbol)
                    Spacer()
                    ForEach([true, false], id: \.self) { enabled in
                        Button {
                            controls.apply(.feature(.frameButtons, enabled))
                        } label: {
                            Text(enabled ? "On" : "Off")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 44, height: 25)
                                .background(state.features[.frameButtons] == enabled ? Color.accentColor : Color.primary.opacity(0.07), in: Capsule())
                                .foregroundStyle(state.features[.frameButtons] == enabled ? Color.white : .primary)
                        }
                        .buttonStyle(PressStyle())
                        .accessibilityLabel("Turn frame buttons \(enabled ? "on" : "off")")
                    }
                }
                Text("Off disables the physical controls on the glasses. This setting shows your last choice here.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func featureRow(_ feature: Feature) -> some View {
        switchRow(title: feature.title, symbol: feature.symbol, enabled: state.features[feature]) {
            controls.apply(.feature(feature, $0))
        }
    }

    private func inputRow(_ mode: InputMode, shortcut: ShortcutAction) -> some View {
        switchRow(title: mode.title, symbol: mode.symbol, enabled: state.inputMode.map { $0 == mode },
                  shortcut: shortcuts.label(for: shortcut)) {
            controls.apply(.inputMode($0 ? mode : .normal))
        }
    }

    @ViewBuilder private func switchRow(title: String, symbol: String, enabled: Bool?,
                                        shortcut: String? = nil, change: @escaping @MainActor (Bool) -> Void) -> some View {
        if let enabled {
            Toggle(isOn: Binding(get: { enabled }, set: { change($0) })) {
                HStack(spacing: 8) {
                    RowTitle(title: title, symbol: symbol)
                    Spacer()
                    if let shortcut {
                        Text(verbatim: shortcut).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.switch)
            .accessibilityLabel(title)
        } else {
            HStack {
                RowTitle(title: title, symbol: symbol)
                Spacer()
                Button("On") { change(true) }
                Button("Off") { change(false) }
            }
        }
    }

    private var offline: some View {
        Card {
            VStack(spacing: 9) {
                Image(systemName: "cable.connector").font(.system(size: 25)).foregroundStyle(.secondary)
                Text(controls.busy && controls.failure == nil ? "Looking for glasses…" : "Glasses controls unavailable")
                    .font(.headline)
                Text(controls.offlineHint).foregroundStyle(.secondary)
                    .font(.system(size: 12)).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { controls.refresh(); displays.refresh() }
                    .disabled(controls.busy).padding(.top, 3)
            }
            .padding(10)
        }
    }

    private var footer: some View {
        HStack {
            Button(action: openShortcuts) {
                HStack(spacing: 6) {
                    Image(systemName: "keyboard")
                    Text("Shortcuts…")
                    if !shortcuts.preferences.enabled {
                        Text("Off").font(.caption)
                    } else if !shortcuts.unavailable.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
            }
            Spacer()
            if controls.connected {
                Button { more.toggle() } label: {
                    HStack(spacing: 5) {
                        if more { Image(systemName: "chevron.left").font(.caption) }
                        Text(more ? "Back to controls" : "More controls")
                        if !more { Image(systemName: "chevron.right").font(.caption) }
                    }
                }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .buttonStyle(PressStyle())
    }
}

struct DisplayCard: View {
    let display: MacDisplay
    let controller: DisplayController

    var body: some View {
        Card {
            Toggle(isOn: Binding(get: { display.mirrored }, set: { controller.toggleMirroring(to: $0) })) {
                HStack {
                    RowTitle(title: "Display mirroring", symbol: "rectangle.on.rectangle")
                    Spacer()
                }
            }
            .toggleStyle(.switch)
            .disabled(display.mirrorChange == nil)
            .help(display.mirrorChange == nil ? "Connect a second screen or use Mac Display Settings." :
                    "Share one desktop between your Mac and glasses. Turn off for an extended desktop.")
            HStack {
                RowTitle(title: display.mirrored ? "Shared resolution" : "Resolution", symbol: "display")
                Spacer()
                Menu {
                    ForEach([true, false], id: \.self) { hiDPI in
                        let resolutions = display.desktop.resolutions.filter { $0.hiDPI == hiDPI }
                        if !resolutions.isEmpty {
                            Section(hiDPI ? "HiDPI" : "Standard") {
                                ForEach(resolutions, id: \.self) { resolution in
                                    Button {
                                        if let mode = display.desktop.mode(at: resolution) { controller.choose(mode, for: .desktop) }
                                    } label: {
                                        if display.desktop.current.resolution == resolution {
                                            Label(resolution.label, systemImage: "checkmark")
                                        } else { Text(verbatim: resolution.label) }
                                    }
                                }
                            }
                        }
                    }
                } label: { picker(display.desktop.current.resolution.label) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Resolution").accessibilityValue(display.desktop.current.resolution.label)
                .disabled(display.desktop.resolutions.count < 2)
                .help(display.mirrored ? "Resize the desktop shared by both screens." : "Change the desktop size on your glasses.")
            }

            HStack {
                RowTitle(title: "Refresh rate", symbol: "gauge.with.dots.needle.50percent")
                Spacer()
                Menu {
                    ForEach(display.glasses.rates, id: \.self) { mode in
                        Button { controller.choose(mode, for: .glasses) } label: {
                            if mode == display.glasses.current { Label(mode.frequency, systemImage: "checkmark") }
                            else { Text(verbatim: mode.frequency) }
                        }
                    }
                } label: { picker(display.glasses.current.frequency) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Refresh rate").accessibilityValue(display.glasses.current.frequency)
                .disabled(display.glasses.rates.count < 2)
                .help("Set the refresh rate of the glasses.")
            }
        }
    }

    private func picker(_ text: String) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: text)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(.secondary)
    }
}
