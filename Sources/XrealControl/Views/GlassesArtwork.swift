import SwiftUI

/// A small vector drawing shared by the popover and the app icon.
/// The reflections get lighter as the lenses clear.
struct GlassesArtwork: View {
    var tint: LensTint = .dark

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 120, y: size.height / 52)
            for side in [false, true] {
                var c = context
                if side {
                    c.translateBy(x: 120, y: 0)
                    c.scaleBy(x: -1, y: 1)
                }
                var frame = Path()
                frame.move(to: CGPoint(x: 60.1, y: 5))
                frame.addCurve(to: CGPoint(x: 3, y: 5), control1: CGPoint(x: 44, y: 2), control2: CGPoint(x: 20, y: 2))
                frame.addQuadCurve(to: CGPoint(x: 0, y: 9), control: CGPoint(x: 0, y: 5))
                frame.addLine(to: CGPoint(x: 1, y: 17))
                frame.addQuadCurve(to: CGPoint(x: 5, y: 20), control: CGPoint(x: 1, y: 19))
                frame.addLine(to: CGPoint(x: 10, y: 40))
                frame.addCurve(to: CGPoint(x: 20, y: 48), control1: CGPoint(x: 11, y: 46), control2: CGPoint(x: 14, y: 47))
                frame.addQuadCurve(to: CGPoint(x: 43, y: 46), control: CGPoint(x: 31, y: 50))
                frame.addCurve(to: CGPoint(x: 55, y: 27), control1: CGPoint(x: 52, y: 44), control2: CGPoint(x: 52, y: 34))
                frame.addQuadCurve(to: CGPoint(x: 60.1, y: 22), control: CGPoint(x: 57, y: 22))
                frame.closeSubpath()
                c.fill(frame, with: .linearGradient(Gradient(colors: [
                    Color(white: 0.32), Color(white: 0.09), Color(white: 0.04), Color(white: 0.14)
                ]), startPoint: CGPoint(x: 0, y: 3), endPoint: CGPoint(x: 0, y: 48)))

                var lens = Path()
                lens.move(to: CGPoint(x: 10, y: 15))
                lens.addCurve(to: CGPoint(x: 15, y: 10), control1: CGPoint(x: 9, y: 11), control2: CGPoint(x: 11, y: 10))
                lens.addQuadCurve(to: CGPoint(x: 47, y: 11), control: CGPoint(x: 29, y: 8))
                lens.addQuadCurve(to: CGPoint(x: 51, y: 18), control: CGPoint(x: 53, y: 12))
                lens.addLine(to: CGPoint(x: 46, y: 36))
                lens.addQuadCurve(to: CGPoint(x: 39, y: 42), control: CGPoint(x: 45, y: 41))
                lens.addQuadCurve(to: CGPoint(x: 21, y: 43), control: CGPoint(x: 30, y: 44))
                lens.addQuadCurve(to: CGPoint(x: 15, y: 37), control: CGPoint(x: 16, y: 42))
                lens.closeSubpath()
                let colors: [Color] = switch tint {
                case .clear: [.white, .init(red: 0.67, green: 0.81, blue: 0.95), .init(white: 0.96)]
                case .medium: [.init(red: 0.43, green: 0.69, blue: 0.92), .init(white: 0.33), .init(red: 0.36, green: 0.38, blue: 0.55)]
                case .dark: [.init(red: 0.22, green: 0.49, blue: 0.78), .init(red: 0.07, green: 0.10, blue: 0.21), .init(red: 0.24, green: 0.19, blue: 0.42)]
                }
                c.fill(lens, with: .linearGradient(Gradient(colors: colors), startPoint: CGPoint(x: 12, y: 6), endPoint: CGPoint(x: 42, y: 45)))
                c.stroke(lens, with: .color(.white.opacity(0.24)), lineWidth: 0.85)
                c.clip(to: lens)
                var glint = Path()
                glint.move(to: CGPoint(x: 5, y: 3))
                glint.addLine(to: CGPoint(x: 45, y: 3))
                glint.addLine(to: CGPoint(x: 8, y: 35))
                glint.closeSubpath()
                c.fill(glint, with: .linearGradient(Gradient(colors: [.white.opacity(0.45), .clear]), startPoint: CGPoint(x: 5, y: 10), endPoint: CGPoint(x: 30, y: 21)))
            }
        }
        .aspectRatio(120 / 52, contentMode: .fit)
        .accessibilityHidden(true)
    }
}
