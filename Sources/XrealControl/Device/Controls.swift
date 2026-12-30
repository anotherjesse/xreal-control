import Foundation

enum LensTint: Int, CaseIterable, Sendable {
    case clear, medium, dark

    var title: String {
        switch self {
        case .clear: "Clear"
        case .medium: "Medium"
        case .dark: "Dark"
        }
    }

    var next: Self {
        switch self {
        case .clear: .medium
        case .medium: .dark
        case .dark: .clear
        }
    }
}

enum SpatialMode: Int, CaseIterable, Sendable {
    // These are the values returned by the spatial-mode getter. UltraWide
    // has its own switch and must never be sent as mode 3.
    case anchor = 0, follow, sideView, ultraWide

    var title: String {
        switch self {
        case .follow: "Follow"
        case .anchor: "Anchor"
        case .sideView: "Side View"
        case .ultraWide: "UltraWide"
        }
    }

    var symbol: String {
        switch self {
        case .follow: "rectangle.on.rectangle.angled"
        case .anchor: "pin.fill"
        case .sideView: "pip"
        case .ultraWide: "arrow.left.and.right"
        }
    }

    var help: String {
        switch self {
        case .follow: "Move the screen with your head."
        case .anchor: "Keep the screen fixed in space."
        case .sideView: "Move a smaller screen to the edge of your view."
        case .ultraWide: "Switch to a wide desktop. The display may blink briefly."
        }
    }
}

/// The two 3D switches are views of a single hardware input selector.
enum InputMode: Int, CaseIterable, Sendable {
    case normal = 0, fullSBS = 1, real3D = 2

    var title: String {
        switch self {
        case .normal: "Normal 2D"
        case .fullSBS: "Full SBS"
        case .real3D: "REAL 3D"
        }
    }

    var symbol: String {
        switch self {
        case .normal: "rectangle"
        case .fullSBS: "rectangle.split.2x1"
        case .real3D: "cube"
        }
    }
}

/// Strength of the conversion performed inside the glasses. This setting
/// is independent of the virtual screen's distance, which is measured in metres.
enum DepthEffect: Int, CaseIterable, Sendable {
    case soft = 1, natural = 2, enhanced = 3, furious = 4

    var title: String {
        switch self {
        case .soft: "Soft"
        case .natural: "Natural"
        case .enhanced: "Enhanced"
        case .furious: "Furious"
        }
    }
}

enum Feature: CaseIterable, Sendable {
    case stabilizer, wearDetection, frameButtons

    var title: String {
        switch self {
        case .stabilizer: "Stabilizer"
        case .wearDetection: "Wear detection"
        case .frameButtons: "Frame buttons"
        }
    }

    var symbol: String {
        switch self {
        case .stabilizer: "viewfinder.circle"
        case .wearDetection: "eye"
        case .frameButtons: "switch.2"
        }
    }
}

enum Control: Equatable, Sendable {
    case brightness(Int)
    case tint(LensTint)
    case mode(SpatialMode)
    case inputMode(InputMode)
    case depthEffect(DepthEffect)
    case recenter
    case size(Int)       // percent
    case distance(Int)   // tenths of a metre
    case feature(Feature, Bool)

    static let brightnessRange = 0...9
    static let sizeRange = 35...130
    static let distanceRange = 10...100

    var description: String {
        switch self {
        case let .brightness(level): "Brightness \(level) / 9"
        case let .tint(tint): "\(tint.title) lenses"
        case let .mode(mode): mode.title
        case let .inputMode(mode): mode.title
        case let .depthEffect(effect): "REAL 3D · \(effect.title)"
        case .recenter: "Recentered"
        case let .size(percent): "Screen size \(percent)%"
        case let .distance(value): "Distance \(value / 10).\(value % 10) m"
        case let .feature(feature, enabled): "\(feature.title) \(enabled ? "on" : "off")"
        }
    }

    var symbol: String {
        switch self {
        case .brightness: "sun.max.fill"
        case .tint: "sunglasses.fill"
        case let .mode(mode): mode.symbol
        case let .inputMode(mode): mode.symbol
        case .depthEffect: "square.3.layers.3d"
        case .recenter: "scope"
        case .size: "arrow.up.left.and.arrow.down.right"
        case .distance: "square.stack.3d.up"
        case let .feature(feature, _): feature.symbol
        }
    }
}

struct GlassesState: Sendable, Equatable {
    var name = "XREAL"
    var firmware = ""
    var brightness: Int?
    var tint: LensTint?
    var lastTint: LensTint = .dark
    var mode: SpatialMode?
    var modeIsLive = false
    var ultraWide: Bool?
    var inputMode: InputMode?
    var depthEffect: DepthEffect?
    var screenSize: Int?
    var distance: Int?
    var features: [Feature: Bool] = [:]

    mutating func record(_ change: Control) {
        switch change {
        case let .brightness(value): brightness = value
        case let .tint(value):
            tint = value
            if value != .clear { lastTint = value }
        case let .mode(value):
            mode = value
            ultraWide = value == .ultraWide
        case let .inputMode(value):
            inputMode = value
            if value != .real3D { depthEffect = nil }
        case let .depthEffect(effect): depthEffect = effect
        case let .size(value): screenSize = value
        case let .distance(value): distance = value
        case let .feature(key, value): features[key] = value
        case .recenter: break
        }
    }
}

enum DeviceError: LocalizedError, Equatable {
    case offline, networkPermission, timeout, invalidReply, unsupported
    case rejected(Int), invalidValue, unknownState, depthNotConfirmed, eyeBusy

    var errorDescription: String? {
        switch self {
        case .offline: "Connect your glasses using a USB-C cable with video and data support."
        case .networkPermission: "Allow XREAL Control in System Settings › Privacy & Security › Local Network."
        case .timeout: "The glasses didn’t reply. Check the USB-C connection and try again."
        case .invalidReply: "Couldn’t read the response from the glasses."
        case .unsupported: "This control is unavailable on your firmware."
        case .rejected(5001): "The display is still switching. Try again in a moment."
        case let .rejected(status): "The glasses declined the change (\(status))."
        case .invalidValue: "The setting is outside the supported range."
        case .unknownState: "Choose a value in XREAL Control before using this shortcut."
        case .eyeBusy: "The Eye camera is in use. Try again when it stops."
        case .depthNotConfirmed: "The glasses didn’t confirm the new depth. Check 3D Effect on the glasses."
        }
    }

    var isConnectionFailure: Bool {
        switch self {
        case .offline, .networkPermission, .timeout, .invalidReply: true
        default: false
        }
    }
}
