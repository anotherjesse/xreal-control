import AppKit
import CoreGraphics
import IOKit.graphics

struct Resolution: Hashable, Sendable {
    let width: Int
    let height: Int
    let hiDPI: Bool

    var label: String {
        "\(width) × \(height)" + (hiDPI ? " HiDPI" : "")
    }
}

struct VideoMode: Hashable, Sendable {
    let resolution: Resolution
    let milliHertz: Int

    init(resolution: Resolution, milliHertz: Int) {
        self.resolution = resolution
        self.milliHertz = milliHertz
    }

    init(_ mode: CGDisplayMode) {
        resolution = Resolution(width: mode.width, height: mode.height, hiDPI: mode.pixelWidth > mode.width)
        milliHertz = Int((mode.refreshRate * 1000).rounded())
    }

    var frequency: String {
        if milliHertz == 0 { return "Automatic" }
        let hz = Double(milliHertz) / 1000
        return hz.formatted(.number.precision(.fractionLength(0...2))) + " Hz"
    }
}

struct DisplayNode: Sendable, Equatable {
    let id: CGDirectDisplayID
    var mirrors: CGDirectDisplayID = kCGNullDirectDisplay
    var isMain = false
    var isBuiltIn = false
    var locked = false
}

struct MirrorChange: Sendable, Equatable {
    let follower: CGDirectDisplayID
    let source: CGDirectDisplayID

    var enabling: Bool { source != kCGNullDirectDisplay }

    /// The built-in display can be mirroring the glasses, in which case
    /// asking the glasses themselves to stop mirroring has no effect.
    static func plan(for target: DisplayNode, among nodes: [DisplayNode]) -> Self? {
        guard !target.locked else { return nil }
        if target.mirrors != kCGNullDirectDisplay {
            return Self(follower: target.id, source: kCGNullDirectDisplay)
        }
        let followers = nodes.filter { $0.mirrors == target.id }
        if !followers.isEmpty {
            // Avoid dismantling a whole multi-display group with one click.
            guard followers.count == 1, !followers[0].locked else { return nil }
            return Self(follower: followers[0].id, source: kCGNullDirectDisplay)
        }
        let candidates = nodes.filter { $0.id != target.id && $0.mirrors == kCGNullDirectDisplay && !$0.locked }
        if !target.isMain, let main = candidates.first(where: \.isMain) {
            return Self(follower: target.id, source: main.id)
        }
        // If the glasses are primary, keep them primary when re-mirroring.
        let free = candidates.filter { node in !nodes.contains { $0.mirrors == node.id } }
        guard let other = free.first(where: \.isBuiltIn) ?? (free.count == 1 ? free[0] : nil) else { return nil }
        return Self(follower: other.id, source: target.id)
    }
}

struct ScreenModes: Sendable, Equatable {
    let id: CGDirectDisplayID
    let current: VideoMode
    let modes: [VideoMode]

    var resolutions: [Resolution] {
        Set(modes.map(\.resolution)).sorted {
            if $0.width != $1.width { return $0.width > $1.width }
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.hiDPI && !$1.hiDPI
        }
    }

    var rates: [VideoMode] {
        modes.filter { $0.resolution == current.resolution }.sorted { $0.milliHertz > $1.milliHertz }
    }

    func mode(at resolution: Resolution) -> VideoMode? {
        let choices = modes.filter { $0.resolution == resolution }
        return choices.first { $0.milliHertz == current.milliHertz } ?? choices.max { $0.milliHertz < $1.milliHertz }
    }
}

enum DisplayTarget {
    case desktop, glasses
}

struct MacDisplay: Sendable, Equatable {
    let name: String
    let glasses: ScreenModes
    let desktop: ScreenModes
    let desktopBounds: CGSize
    let mirrored: Bool
    let mirrorChange: MirrorChange?

    subscript(_ target: DisplayTarget) -> ScreenModes {
        target == .desktop ? desktop : glasses
    }

    func sameScreens(as other: Self) -> Bool {
        glasses.id == other.glasses.id && desktop.id == other.desktop.id &&
        mirrored == other.mirrored && mirrorChange == other.mirrorChange
    }

    func sameConfiguration(as other: Self) -> Bool {
        sameScreens(as: other) && glasses.current == other.glasses.current && desktop.current == other.desktop.current
    }

    func matches(_ mode: VideoMode, for target: DisplayTarget) -> Bool {
        switch target {
        case .desktop:
            // A follower can report a mode change without resizing a single
            // window. Only the active desktop's logical bounds count here.
            desktop.current.resolution == mode.resolution &&
            desktopBounds.width == CGFloat(mode.resolution.width) &&
            desktopBounds.height == CGFloat(mode.resolution.height)
        case .glasses:
            glasses.current == mode
        }
    }
}

enum DisplayFailure: LocalizedError {
    case unavailable, configuration, stale, restore, mirror

    var errorDescription: String? {
        switch self {
        case .unavailable: "No XREAL display found. Check the USB-C connection."
        case .configuration: "macOS couldn’t apply this display setting. Try again outside full screen."
        case .stale: "The display setup changed. Choose the setting again."
        case .restore: "Couldn’t restore the previous mode. Open Displays in System Settings."
        case .mirror: "Use Displays in System Settings to arrange this set of screens."
        }
    }
}

@MainActor
protocol DisplaySystem {
    func read() -> MacDisplay?
    func setMode(_ mode: VideoMode, for target: DisplayTarget, on display: MacDisplay) throws
    func setMirroring(_ change: MirrorChange, on display: MacDisplay) throws
}

@MainActor
struct QuartzDisplays: DisplaySystem {
    private let finish: (CGDisplayConfigRef) -> CGError

    init(finish: @escaping (CGDisplayConfigRef) -> CGError = { CGCompleteDisplayConfiguration($0, .forSession) }) {
        self.finish = finish
    }

    private func allModes(for id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        let required = UInt32(kDisplayModeValidFlag | kDisplayModeSafeFlag)
        return modes.filter { $0.isUsableForDesktopGUI() && $0.ioFlags & required == required }
    }

    private func screenModes(for id: CGDirectDisplayID) -> ScreenModes? {
        guard let native = CGDisplayCopyDisplayMode(id) else { return nil }
        let current = VideoMode(native)
        var seen = Set<VideoMode>()
        let modes = (allModes(for: id).map(VideoMode.init) + [current]).filter { seen.insert($0).inserted }
        return ScreenModes(id: id, current: current, modes: modes)
    }

    func read() -> MacDisplay? {
        // NSScreen omits mirror followers. Query online displays, including
        // inactive ones, and use the XREAL EDID when a name isn't available.
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        let online = ids.prefix(Int(count))
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                names[number.uint32Value] = screen.localizedName
            }
        }
        let glasses = online.filter { id in
            guard CGDisplayIsBuiltin(id) == 0 else { return false }
            return names[id]?.localizedCaseInsensitiveContains("XREAL") == true
                || (CGDisplayVendorNumber(id) == 0x3647 && CGDisplayModelNumber(id) & 0xff00 == 0x4100)
        }
        guard glasses.count == 1, let id = glasses.first, let output = screenModes(for: id) else { return nil }
        let nodes = online.map {
            DisplayNode(id: $0, mirrors: CGDisplayMirrorsDisplay($0), isMain: CGDisplayIsMain($0) != 0,
                        isBuiltIn: CGDisplayIsBuiltin($0) != 0, locked: CGDisplayIsAlwaysInMirrorSet($0) != 0)
        }
        guard let target = nodes.first(where: { $0.id == id }) else { return nil }
        let change = MirrorChange.plan(for: target, among: nodes)
        let mirrored = CGDisplayIsInMirrorSet(id) != 0
        // A mirrored XREAL can be the source OR the follower. macOS draws
        // the one shared desktop on the source. The follower has independent
        // scan-out timings but cannot resize that desktop.
        let sourceID = target.mirrors == kCGNullDirectDisplay ? id : target.mirrors
        guard CGDisplayIsActive(sourceID) != 0,
              let source = sourceID == id ? output : screenModes(for: sourceID) else { return nil }
        // A hardware mirror set without an identifiable source/follower
        // pair must be managed from System Settings.
        let availableChange = change.flatMap { $0.enabling != mirrored ? $0 : nil }
        return MacDisplay(name: names[id] ?? "XREAL", glasses: output, desktop: source,
                          desktopBounds: CGDisplayBounds(sourceID).size, mirrored: mirrored,
                          mirrorChange: availableChange)
    }

    func setMirroring(_ change: MirrorChange, on display: MacDisplay) throws {
        guard let latest = read(), latest.sameScreens(as: display), latest.mirrorChange == change else {
            throw DisplayFailure.stale
        }
        try configure { CGConfigureDisplayMirrorOfDisplay($0, change.follower, change.source) }
    }

    func setMode(_ mode: VideoMode, for target: DisplayTarget, on display: MacDisplay) throws {
        let id = display[target].id
        guard let latest = read(), latest.sameConfiguration(as: display),
              let native = allModes(for: id).first(where: { VideoMode($0) == mode })
        else { throw DisplayFailure.stale }
        try configure { CGConfigureDisplayWithDisplayMode($0, id, native, nil) }
    }

    private func configure(_ apply: (CGDisplayConfigRef) -> CGError) throws {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { throw DisplayFailure.configuration }
        guard apply(config) == .success else {
            CGCancelDisplayConfiguration(config)
            throw DisplayFailure.configuration
        }
        guard finish(config) == .success else {
            throw DisplayFailure.configuration
        }
    }
}
