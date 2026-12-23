import AppKit
import SwiftUI

@main @MainActor
struct MakeIcon {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let badge = RoundedRectangle(cornerRadius: 191, style: .continuous)
        let art = ZStack {
            badge.fill(LinearGradient(colors: [Color(red: 0.32, green: 0.92, blue: 0.96),
                                              Color(red: 0.09, green: 0.52, blue: 0.98),
                                              Color(red: 0.22, green: 0.23, blue: 0.84)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(badge.strokeBorder(.white.opacity(0.35), lineWidth: 5))
            .frame(width: 825, height: 825)
            .shadow(color: .black.opacity(0.23), radius: 13, y: 12)
            GlassesArtwork().frame(width: 705)
                .shadow(color: .white.opacity(0.35), radius: 1, y: -4)
                .shadow(color: Color.black.opacity(0.34), radius: 12, y: 21)
        }
        .frame(width: 1024, height: 1024)
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let renderer = ImageRenderer(content: art)
                renderer.scale = CGFloat(size * scale) / 1024
                guard let image = renderer.cgImage,
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                else { throw CocoaError(.fileWriteUnknown) }
                let file = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
                try data.write(to: directory.appendingPathComponent(file))
            }
        }
    }
}
