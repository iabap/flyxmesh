import SwiftUI

struct SiteBrandIcon: View {
    let siteID: String
    var size: CGFloat = 28
    @Environment(\.colorScheme) private var colorScheme

    private var brand: Color {
        switch siteID {
        case "google": color(0x4285F4)
        case "chatgpt": color(0x10A37F)
        case "openai": color(colorScheme == .dark ? 0xCAD6EC : 0x344357)
        case "gemini": color(0x4E86F5)
        case "claude": color(0xD97757)
        case "github": color(colorScheme == .dark ? 0xECF0F7 : 0x24292F)
        case "youtube": color(0xFF0000)
        case "netflix": color(0xE50914)
        case "disney": color(colorScheme == .dark ? 0x91B1FF : 0x113CCF)
        default: FlyxTheme.accent
        }
    }

    var body: some View {
        Group {
            if ["google", "chatgpt", "openai", "gemini", "claude", "github", "youtube", "netflix", "disney"].contains(siteID) {
                Canvas { context, bounds in
                    var context = context
                    let scale = min(bounds.width, bounds.height) / 28
                    context.scaleBy(x: scale, y: scale)
                    context.translateBy(x: 5, y: 5)
                    draw(in: context)
                }
            } else {
                Image(systemName: "globe")
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundStyle(brand)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: size, height: size)
        .background(brand.opacity(colorScheme == .dark ? 0.17 : 0.10),
                    in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext) {
        switch siteID {
        case "google": google(in: context)
        case "chatgpt": knot(in: context)
        case "openai": api(in: context)
        case "gemini": gemini(in: context)
        case "claude": claude(in: context)
        case "github": github(in: context)
        case "youtube":
            let box = Path(roundedRect: CGRect(x: 0, y: 3, width: 18, height: 12), cornerRadius: 3.2)
            context.fill(box, with: .color(brand))
            context.fill(polygon([CGPoint(x: 7, y: 6), CGPoint(x: 12.8, y: 9), CGPoint(x: 7, y: 12)]), with: .color(.white))
        case "netflix":
            context.fill(Path(CGRect(x: 4.2, y: 0.8, width: 3.4, height: 16.4)), with: .color(color(0xB20710)))
            context.fill(Path(CGRect(x: 10.4, y: 0.8, width: 3.4, height: 16.4)), with: .color(color(0xB20710)))
            context.fill(polygon([CGPoint(x: 4.2, y: 0.8), CGPoint(x: 7.8, y: 0.8),
                                  CGPoint(x: 13.8, y: 17.2), CGPoint(x: 10.1, y: 16.8)]), with: .color(brand))
        case "disney": disney(in: context)
        default: break
        }
    }

    private func google(in context: GraphicsContext) {
        // The four arc sections join at the transitions around the G.
        for (start, end, hex) in [(38.0, 135.0, 0x34A853), (135.0, 172.0, 0xFBBC05),
                                   (172.0, 207.0, 0xFBBC05), (207.0, 316.0, 0xEA4335),
                                   (0.0, 42.0, 0x4285F4)] {
            var arc = Path()
            arc.addArc(center: CGPoint(x: 9, y: 9), radius: 6.6,
                       startAngle: .degrees(start), endAngle: .degrees(end), clockwise: false)
            context.stroke(arc, with: .color(color(UInt32(hex))), lineWidth: 3.2)
        }
        context.fill(Path(CGRect(x: 9, y: 7.6, width: 8.2, height: 3.1)), with: .color(brand))
    }

    private func knot(in context: GraphicsContext) {
        for index in 0..<6 {
            var strand = context
            strand.translateBy(x: 9, y: 9)
            strand.rotate(by: .degrees(Double(index) * 60))
            var path = Path()
            path.move(to: CGPoint(x: 0.3, y: -3.1))
            path.addLine(to: CGPoint(x: -2.7, y: -1.5))
            path.addLine(to: CGPoint(x: -2.7, y: -4.8))
            path.addQuadCurve(to: CGPoint(x: 4.1, y: -6.9), control: CGPoint(x: -1.5, y: -10.3))
            path.addQuadCurve(to: CGPoint(x: 5.3, y: -4.4), control: CGPoint(x: 5.1, y: -6.2))
            strand.stroke(path, with: .color(brand), style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
        }
    }

    private func api(in context: GraphicsContext) {
        let frame = polygon([CGPoint(x: 9, y: 0.9), CGPoint(x: 16.3, y: 5.1), CGPoint(x: 16.3, y: 12.9),
                             CGPoint(x: 9, y: 17.1), CGPoint(x: 1.7, y: 12.9), CGPoint(x: 1.7, y: 5.1)])
        var terminal = Path()
        terminal.move(to: CGPoint(x: 5.3, y: 6.4))
        terminal.addLine(to: CGPoint(x: 8, y: 9))
        terminal.addLine(to: CGPoint(x: 5.3, y: 11.6))
        terminal.move(to: CGPoint(x: 9.7, y: 11.6))
        terminal.addLine(to: CGPoint(x: 12.8, y: 11.6))
        let style = StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round)
        context.stroke(frame, with: .color(brand), style: style)
        context.stroke(terminal, with: .color(brand), style: style)
    }

    private func gemini(in context: GraphicsContext) {
        var star = Path()
        star.move(to: CGPoint(x: 9, y: 0.2))
        star.addQuadCurve(to: CGPoint(x: 17.8, y: 9), control: CGPoint(x: 10.6, y: 7.4))
        star.addQuadCurve(to: CGPoint(x: 9, y: 17.8), control: CGPoint(x: 10.6, y: 10.6))
        star.addQuadCurve(to: CGPoint(x: 0.2, y: 9), control: CGPoint(x: 7.4, y: 10.6))
        star.addQuadCurve(to: CGPoint(x: 9, y: 0.2), control: CGPoint(x: 7.4, y: 7.4))
        star.closeSubpath()
        context.fill(star, with: .linearGradient(Gradient(colors: [brand, color(0x9B72CB)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 18, y: 18)))
    }

    private func claude(in context: GraphicsContext) {
        let lengths: [CGFloat] = [8.0, 6.7, 8.2, 7.4, 8.1, 7.0, 8.0, 7.6, 6.7, 8.2]
        for (index, length) in lengths.enumerated() {
            var ray = context
            ray.translateBy(x: 9, y: 9)
            ray.rotate(by: .degrees(Double(index) * 36 - 14))
            var path = Path()
            path.move(to: CGPoint(x: -0.7, y: 0.2))
            path.addLine(to: CGPoint(x: length, y: 0))
            ray.stroke(path, with: .color(brand), style: StrokeStyle(lineWidth: index.isMultiple(of: 3) ? 1.9 : 1.45,
                                                                      lineCap: .round))
        }
    }

    private func github(in context: GraphicsContext) {
        var cat = Path()
        cat.move(to: CGPoint(x: 2.9, y: 6.4))
        cat.addQuadCurve(to: CGPoint(x: 2.9, y: 2.0), control: CGPoint(x: 2.1, y: 4.4))
        cat.addQuadCurve(to: CGPoint(x: 6.5, y: 3.4), control: CGPoint(x: 4.4, y: 1.8))
        cat.addQuadCurve(to: CGPoint(x: 11.5, y: 3.4), control: CGPoint(x: 9, y: 2.8))
        cat.addQuadCurve(to: CGPoint(x: 15.1, y: 2.0), control: CGPoint(x: 13.9, y: 1.8))
        cat.addQuadCurve(to: CGPoint(x: 15.1, y: 6.4), control: CGPoint(x: 15.9, y: 4.5))
        cat.addCurve(to: CGPoint(x: 11.5, y: 12.6), control1: CGPoint(x: 18.1, y: 10.1), control2: CGPoint(x: 15.0, y: 12.4))
        cat.addQuadCurve(to: CGPoint(x: 12.6, y: 15.1), control: CGPoint(x: 12.6, y: 13.5))
        cat.addLine(to: CGPoint(x: 12.6, y: 17))
        cat.addLine(to: CGPoint(x: 5.9, y: 17))
        cat.addLine(to: CGPoint(x: 5.9, y: 15.7))
        cat.addCurve(to: CGPoint(x: 1.8, y: 13.9), control1: CGPoint(x: 3.4, y: 16.7), control2: CGPoint(x: 2.6, y: 15.3))
        cat.addQuadCurve(to: CGPoint(x: 0.6, y: 12.7), control: CGPoint(x: 1.3, y: 13.0))
        cat.addCurve(to: CGPoint(x: 4.0, y: 14.0), control1: CGPoint(x: 1.7, y: 11.9), control2: CGPoint(x: 2.7, y: 13.4))
        cat.addQuadCurve(to: CGPoint(x: 6.0, y: 14.2), control: CGPoint(x: 4.7, y: 14.5))
        cat.addQuadCurve(to: CGPoint(x: 6.5, y: 12.6), control: CGPoint(x: 6.2, y: 13.3))
        cat.addCurve(to: CGPoint(x: 2.9, y: 6.4), control1: CGPoint(x: 2.6, y: 12.3), control2: CGPoint(x: 0.4, y: 9.5))
        cat.closeSubpath()
        context.fill(cat, with: .color(brand))
    }

    private func disney(in context: GraphicsContext) {
        var arc = Path()
        arc.move(to: CGPoint(x: 1.2, y: 9))
        arc.addCurve(to: CGPoint(x: 16.1, y: 8.5), control1: CGPoint(x: 4.9, y: 2.5), control2: CGPoint(x: 12.6, y: 1.6))
        var plus = Path()
        plus.move(to: CGPoint(x: 10.1, y: 12.1))
        plus.addLine(to: CGPoint(x: 17.1, y: 12.1))
        plus.move(to: CGPoint(x: 13.6, y: 8.6))
        plus.addLine(to: CGPoint(x: 13.6, y: 15.6))
        var flourish = Path()
        flourish.move(to: CGPoint(x: 1.6, y: 13))
        flourish.addQuadCurve(to: CGPoint(x: 7.1, y: 11.7), control: CGPoint(x: 5.9, y: 9.3))
        flourish.addQuadCurve(to: CGPoint(x: 3.4, y: 16.1), control: CGPoint(x: 9.1, y: 14.4))
        flourish.move(to: CGPoint(x: 3.6, y: 11.4))
        flourish.addLine(to: CGPoint(x: 3.2, y: 16.5))
        let style = StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)
        context.stroke(arc, with: .color(brand.opacity(0.8)), style: style)
        context.stroke(plus, with: .color(brand), style: style)
        context.stroke(flourish, with: .color(brand), style: style)
    }

    private func polygon(_ points: [CGPoint]) -> Path {
        Path { path in
            path.addLines(points)
            path.closeSubpath()
        }
    }

    private func color(_ hex: UInt32) -> Color {
        Color(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }
}
