import SwiftUI

/// The three Bézier contours use the desktop brand's 256-point coordinate system.
struct FlyxBrandMark: View {
    var color: Color = FlyxTheme.accent

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / 224
            let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: (size.width - 256 * scale) / 2,
                                              ty: (size.height - 256 * scale) / 2)
            for (opacity, contour) in Self.waves {
                var path = Path()
                path.move(to: contour[0].applying(transform))
                for index in stride(from: 1, to: contour.count, by: 3) {
                    path.addCurve(to: contour[index + 2].applying(transform),
                                  control1: contour[index].applying(transform),
                                  control2: contour[index + 1].applying(transform))
                }
                path.closeSubpath()
                context.fill(path, with: .color(color.opacity(opacity)))
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private static let waves: [(Double, [CGPoint])] = [
        (0.3, [
            .init(x: 46, y: 160), .init(x: 47.7, y: 159.2), .init(x: 51.7, y: 156.3),
            .init(x: 56, y: 155), .init(x: 60.3, y: 153.7), .init(x: 66.7, y: 152),
            .init(x: 72, y: 152), .init(x: 77.3, y: 152), .init(x: 82.7, y: 153.2),
            .init(x: 88, y: 155), .init(x: 93.3, y: 156.8), .init(x: 98.7, y: 160.2),
            .init(x: 104, y: 163), .init(x: 109.3, y: 165.8), .init(x: 114.7, y: 169.3),
            .init(x: 120, y: 172), .init(x: 125.3, y: 174.7), .init(x: 130.7, y: 177.5),
            .init(x: 136, y: 179), .init(x: 141.3, y: 180.5), .init(x: 147.3, y: 180.3),
            .init(x: 152, y: 181), .init(x: 156.7, y: 181.7), .init(x: 162, y: 182.7),
            .init(x: 164, y: 183), .init(x: 162, y: 183.5), .init(x: 156.7, y: 184.8),
            .init(x: 152, y: 186), .init(x: 147.3, y: 187.2), .init(x: 141.3, y: 189.2),
            .init(x: 136, y: 190), .init(x: 130.7, y: 190.8), .init(x: 125.3, y: 191.3),
            .init(x: 120, y: 191), .init(x: 114.7, y: 190.7), .init(x: 109.3, y: 189.8),
            .init(x: 104, y: 188), .init(x: 98.7, y: 186.2), .init(x: 93.3, y: 182.7),
            .init(x: 88, y: 180), .init(x: 82.7, y: 177.3), .init(x: 77.3, y: 174.5),
            .init(x: 72, y: 172), .init(x: 66.7, y: 169.5), .init(x: 60.3, y: 167),
            .init(x: 56, y: 165), .init(x: 51.7, y: 163), .init(x: 47.7, y: 160.8),
            .init(x: 46, y: 160),
        ]),
        (0.6, [
            .init(x: 46, y: 124), .init(x: 47.7, y: 123.3), .init(x: 51.7, y: 121.7),
            .init(x: 56, y: 120), .init(x: 60.3, y: 118.3), .init(x: 66.7, y: 115.3),
            .init(x: 72, y: 114), .init(x: 77.3, y: 112.7), .init(x: 82.7, y: 111.8),
            .init(x: 88, y: 112), .init(x: 93.3, y: 112.2), .init(x: 98.7, y: 113.5),
            .init(x: 104, y: 115), .init(x: 109.3, y: 116.5), .init(x: 114.7, y: 118.2),
            .init(x: 120, y: 121), .init(x: 125.3, y: 123.8), .init(x: 130.7, y: 128.8),
            .init(x: 136, y: 132), .init(x: 141.3, y: 135.2), .init(x: 146.7, y: 137.7),
            .init(x: 152, y: 140), .init(x: 157.3, y: 142.3), .init(x: 162.7, y: 144.8),
            .init(x: 168, y: 146), .init(x: 173.3, y: 147.2), .init(x: 178.7, y: 147),
            .init(x: 184, y: 147), .init(x: 189.3, y: 147), .init(x: 195, y: 146.3),
            .init(x: 200, y: 146), .init(x: 205, y: 145.7), .init(x: 211.7, y: 145.2),
            .init(x: 214, y: 145), .init(x: 211.7, y: 146.5), .init(x: 205, y: 151.3),
            .init(x: 200, y: 154), .init(x: 195, y: 156.7), .init(x: 189.3, y: 159.3),
            .init(x: 184, y: 161), .init(x: 178.7, y: 162.7), .init(x: 173.3, y: 163.5),
            .init(x: 168, y: 164), .init(x: 162.7, y: 164.5), .init(x: 157.3, y: 164.8),
            .init(x: 152, y: 164), .init(x: 146.7, y: 163.2), .init(x: 141.3, y: 161.5),
            .init(x: 136, y: 159), .init(x: 130.7, y: 156.5), .init(x: 125.3, y: 152.2),
            .init(x: 120, y: 149), .init(x: 114.7, y: 145.8), .init(x: 109.3, y: 142.7),
            .init(x: 104, y: 140), .init(x: 98.7, y: 137.3), .init(x: 93.3, y: 134.5),
            .init(x: 88, y: 133), .init(x: 82.7, y: 131.5), .init(x: 77.3, y: 131.7),
            .init(x: 72, y: 131), .init(x: 66.7, y: 130.3), .init(x: 60.3, y: 130.2),
            .init(x: 56, y: 129), .init(x: 51.7, y: 127.8), .init(x: 47.7, y: 124.8),
            .init(x: 46, y: 124),
        ]),
        (1, [
            .init(x: 46, y: 86), .init(x: 47.7, y: 85.2), .init(x: 51.7, y: 83.2),
            .init(x: 56, y: 81), .init(x: 60.3, y: 78.8), .init(x: 66.7, y: 75),
            .init(x: 72, y: 73), .init(x: 77.3, y: 71), .init(x: 82.7, y: 69.8),
            .init(x: 88, y: 69), .init(x: 93.3, y: 68.2), .init(x: 98.7, y: 67.7),
            .init(x: 104, y: 68), .init(x: 109.3, y: 68.3), .init(x: 114.7, y: 69.3),
            .init(x: 120, y: 71), .init(x: 125.3, y: 72.7), .init(x: 130.7, y: 75),
            .init(x: 136, y: 78), .init(x: 141.3, y: 81), .init(x: 146.7, y: 85.2),
            .init(x: 152, y: 89), .init(x: 157.3, y: 92.8), .init(x: 162.7, y: 97.7),
            .init(x: 168, y: 101), .init(x: 173.3, y: 104.3), .init(x: 178.7, y: 106.5),
            .init(x: 184, y: 109), .init(x: 189.3, y: 111.5), .init(x: 194.7, y: 114),
            .init(x: 200, y: 116), .init(x: 205.3, y: 118), .init(x: 211.3, y: 119.7),
            .init(x: 216, y: 121), .init(x: 220.7, y: 122.3), .init(x: 226, y: 123.5),
            .init(x: 228, y: 124), .init(x: 226, y: 124.5), .init(x: 220.7, y: 126),
            .init(x: 216, y: 127), .init(x: 211.3, y: 128), .init(x: 205.3, y: 129.5),
            .init(x: 200, y: 130), .init(x: 194.7, y: 130.5), .init(x: 189.3, y: 130.7),
            .init(x: 184, y: 130), .init(x: 178.7, y: 129.3), .init(x: 173.3, y: 127.8),
            .init(x: 168, y: 126), .init(x: 162.7, y: 124.2), .init(x: 157.3, y: 122.2),
            .init(x: 152, y: 119), .init(x: 146.7, y: 115.8), .init(x: 141.3, y: 110.7),
            .init(x: 136, y: 107), .init(x: 130.7, y: 103.3), .init(x: 125.3, y: 99.5),
            .init(x: 120, y: 97), .init(x: 114.7, y: 94.5), .init(x: 109.3, y: 93.3),
            .init(x: 104, y: 92), .init(x: 98.7, y: 90.7), .init(x: 93.3, y: 89.7),
            .init(x: 88, y: 89), .init(x: 82.7, y: 88.3), .init(x: 77.3, y: 88.2),
            .init(x: 72, y: 88), .init(x: 66.7, y: 87.8), .init(x: 60.3, y: 88.3),
            .init(x: 56, y: 88), .init(x: 51.7, y: 87.7), .init(x: 47.7, y: 86.3),
            .init(x: 46, y: 86),
        ]),
    ]
}
