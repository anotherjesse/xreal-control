import Foundation

enum ShortcutAction: String, CaseIterable, Sendable, Codable {
    case panel, brighter, dimmer, toggleTint, cycleTint
    case follow, recenter, sideView, ultraWide, fullSBS, real3D
    case stabilizer, wearDetection, mirroring

    var title: String {
        switch self {
        case .panel: "Show or hide controls"
        case .brighter: "Increase brightness"
        case .dimmer: "Decrease brightness"
        case .toggleTint: "Toggle lens tint"
        case .cycleTint: "Cycle tint levels"
        case .follow: "Follow ↔ Anchor"
        case .recenter: "Recenter"
        case .sideView: "Toggle Side View"
        case .ultraWide: "Toggle UltraWide"
        case .fullSBS: "Toggle Full SBS"
        case .real3D: "Toggle REAL 3D"
        case .stabilizer: "Toggle stabilizer"
        case .wearDetection: "Toggle wear detection"
        case .mirroring: "Toggle Mac mirroring"
        }
    }

    var symbol: String {
        switch self {
        case .panel: "eyeglasses"
        case .brighter: "sun.max"
        case .dimmer: "sun.min"
        case .toggleTint: "sunglasses"
        case .cycleTint: "circle.lefthalf.filled"
        case .follow: SpatialMode.follow.symbol
        case .recenter: "scope"
        case .sideView: SpatialMode.sideView.symbol
        case .ultraWide: SpatialMode.ultraWide.symbol
        case .fullSBS: InputMode.fullSBS.symbol
        case .real3D: InputMode.real3D.symbol
        case .stabilizer: Feature.stabilizer.symbol
        case .wearDetection: Feature.wearDetection.symbol
        case .mirroring: "rectangle.on.rectangle"
        }
    }

    func control(in state: GlassesState) throws -> Control {
        switch self {
        case .panel, .mirroring: throw DeviceError.unsupported // local Mac actions
        case .recenter: return .recenter
        case .brighter, .dimmer:
            guard let level = state.brightness else { throw DeviceError.unknownState }
            return .brightness(self == .brighter ? min(9, level + 1) : max(0, level - 1))
        case .toggleTint:
            return .tint(state.tint == .clear ? state.lastTint : .clear)
        case .cycleTint:
            return .tint(state.tint?.next ?? .clear)
        case .follow:
            return .mode(state.mode == .follow ? .anchor : .follow)
        case .sideView:
            return .mode(state.mode == .sideView ? .follow : .sideView)
        case .ultraWide:
            return .mode(state.mode == .ultraWide ? .follow : .ultraWide)
        case .fullSBS, .real3D:
            guard let current = state.inputMode else { throw DeviceError.unknownState }
            let target: InputMode = self == .fullSBS ? .fullSBS : .real3D
            return .inputMode(current == target ? .normal : target)
        case .stabilizer, .wearDetection:
            let feature: Feature = self == .stabilizer ? .stabilizer : .wearDetection
            guard let enabled = state.features[feature] else { throw DeviceError.unknownState }
            return .feature(feature, !enabled)
        }
    }
}
