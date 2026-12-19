import SwiftUI
import AppKit

/// Native CoreGraphics/SwiftUI vector artwork for the 704×169 Hero banner (Spec §05.1).
/// Always rendered in deep marine dark tones, cached at display scale, zero external image assets.
struct HeroWaveArtworkView: View {
    let artworkOpacity: Double

    var body: some View {
        ZStack {
            Color(srgbHex: 0x102F37)
            Image(nsImage: HeroWaveImageCache.sharedImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 704, height: 169)
                .opacity(artworkOpacity)
        }
        .frame(width: 704, height: 169)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private enum HeroWaveImageCache {
    static let sharedImage: NSImage = renderArtwork(width: 704, height: 169, scale: 2.0)

    private static func renderArtwork(width: CGFloat, height: CGFloat, scale: CGFloat) -> NSImage {
        let pxW = Int(width * scale)
        let pxH = Int(height * scale)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return NSImage(size: NSSize(width: width, height: height))
        }

        // Flip to top-left origin so Spec §05.1 coordinates map 1:1.
        ctx.translateBy(x: 0, y: CGFloat(pxH))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        // 1. Horizontal dark marine gradient (#13323B -> #10262E -> #0B3946 -> #11344C)
        let bgColors: [CGColor] = [
            cgSRGB(0x13323B, 1.0),
            cgSRGB(0x10262E, 1.0),
            cgSRGB(0x0B3946, 1.0),
            cgSRGB(0x11344C, 1.0)
        ]
        if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors as CFArray, locations: [0.0, 0.333, 0.667, 1.0]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: width, y: 130), options: [.drawsAfterEndLocation])
        }

        // 2. Soft cyan radial glow centered at (545, 73), peak opacity 0.32
        let glowColors: [CGColor] = [
            cgSRGB(0x13A2A9, 0.32),
            cgSRGB(0x16779C, 0.0)
        ]
        if let radial = CGGradient(colorsSpace: colorSpace, colors: glowColors as CFArray, locations: [0.0, 1.0]) {
            ctx.saveGState()
            ctx.translateBy(x: 545, y: 73)
            ctx.scaleBy(x: 1.0, y: 115.0 / 210.0)
            ctx.drawRadialGradient(
                radial,
                startCenter: .zero,
                startRadius: 0,
                endCenter: .zero,
                endRadius: 213,
                options: [.drawsAfterEndLocation]
            )
            ctx.restoreGState()
        }

        // 3. Deterministic seeded starfield after x=218 (left 208pt kept calm for text legibility)
        var seed: UInt64 = 144
        func nextRand() -> CGFloat {
            seed = (seed * 16807) % 2_147_483_647
            return CGFloat(seed) / 2_147_483_647.0
        }

        for i in 0..<260 {
            let px = 218.0 + 486.0 * nextRand()
            let py = height * nextRand()
            let fade = min(1.0, max(0.0, (px - 218.0) / 265.0))
            let alpha = min(1.0, (0.18 + nextRand() * 0.72) * fade)
            let rRand = nextRand()
            let radius = 0.20 + 0.70 * rRand * rRand
            ctx.setFillColor(cgSRGB(i % 4 == 0 ? 0x66BEFF : 0x77EBEA, alpha))
            ctx.fillEllipse(in: CGRect(x: px - radius, y: py - radius, width: radius * 2, height: radius * 2))
        }

        // 4. Luminous silk Bezier wave bundles with additive blending
        ctx.setBlendMode(.plusLighter)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        func strokeFadePath(_ path: CGPath, hex: UInt32, alpha: CGFloat, lineWidth: CGFloat, glowBlur: CGFloat = 0) {
            ctx.saveGState()
            if glowBlur > 0 {
                ctx.setShadow(offset: .zero, blur: glowBlur, color: cgSRGB(0x5BF8EC, 0.85))
            }
            ctx.addPath(path)
            ctx.setLineWidth(lineWidth)
            ctx.replacePathWithStrokedPath()
            ctx.clip()

            let gradColors: [CGColor] = [
                cgSRGB(hex, 0.0),
                cgSRGB(hex, alpha * 0.42),
                cgSRGB(hex, alpha),
                cgSRGB(hex, alpha * 0.52)
            ]
            if let lg = CGGradient(colorsSpace: colorSpace, colors: gradColors as CFArray, locations: [0.0, 0.25, 0.71, 1.0]) {
                ctx.drawLinearGradient(lg, start: CGPoint(x: 195, y: 0), end: CGPoint(x: 715, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            ctx.restoreGState()
        }

        // Primary emerald-mint silk bundle (28 strands)
        for i in 0...27 {
            let f = CGFloat(i) / 27.0
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 198, y: 94))
            path.addCurve(
                to: CGPoint(x: 368, y: 76 - 10 * f),
                control1: CGPoint(x: 254, y: 90),
                control2: CGPoint(x: 312, y: 64)
            )
            path.addCurve(
                to: CGPoint(x: 507, y: 76 + 38 * f),
                control1: CGPoint(x: 429, y: 89 - 66 * f),
                control2: CGPoint(x: 453, y: 149 + 29 * f)
            )
            path.addCurve(
                to: CGPoint(x: 580, y: 19 + 4 * f),
                control1: CGPoint(x: 544, y: 25 + 50 * f),
                control2: CGPoint(x: 553, y: 7 + 26 * f)
            )
            path.addCurve(
                to: CGPoint(x: 715, y: 96 - 55 * f),
                control1: CGPoint(x: 629, y: 35 + 14 * f),
                control2: CGPoint(x: 633, y: 154 - 137 * f)
            )

            if i == 1 || i == 20 {
                strokeFadePath(path, hex: 0x7AF9E7, alpha: 0.70, lineWidth: 0.88, glowBlur: 5.5)
            }
            strokeFadePath(path, hex: 0x56E0DB, alpha: 0.17, lineWidth: 0.46)
        }

        // Secondary cyan ribbon & deep ocean ribbon (19 strands)
        for i in 0..<19 {
            let f = CGFloat(i) / 18.0
            let p1 = CGMutablePath()
            p1.move(to: CGPoint(x: 201, y: 90))
            p1.addCurve(
                to: CGPoint(x: 438, y: 109 - 20 * f),
                control1: CGPoint(x: 278, y: 88 - 47 * f),
                control2: CGPoint(x: 365, y: 60 + 22 * f)
            )
            let c1 = CGPoint(x: 511, y: 158 - 62 * f)
            p1.addCurve(
                to: CGPoint(x: 606, y: 95 - 63 * f),
                control1: c1,
                control2: CGPoint(x: 565, y: 99 - 79 * f)
            )
            let c2 = CGPoint(x: 647, y: 91 - 47 * f)
            p1.addCurve(
                to: CGPoint(x: 720, y: 68 - 12 * f),
                control1: c2,
                control2: CGPoint(x: 664, y: 114 - 58 * f)
            )
            strokeFadePath(p1, hex: 0x55D8E5, alpha: i == 0 ? 0.46 : 0.12, lineWidth: i == 0 ? 0.82 : 0.42)

            let p2 = CGMutablePath()
            p2.move(to: CGPoint(x: 235, y: 128))
            p2.addCurve(
                to: CGPoint(x: 456, y: 134 - 40 * f),
                control1: CGPoint(x: 300, y: 134),
                control2: CGPoint(x: 360, y: 128 - 62 * f)
            )
            p2.addCurve(
                to: CGPoint(x: 706, y: 43 + 35 * f),
                control1: CGPoint(x: 552, y: 140 - 18 * f),
                control2: CGPoint(x: 563, y: 34 + 130 * f)
            )
            strokeFadePath(p2, hex: 0x4284C8, alpha: i == 0 ? 0.24 : 0.09, lineWidth: 0.50)
        }

        // Azure accent wave (17 strands)
        for i in 0..<17 {
            let f = CGFloat(i) / 16.0
            let p3 = CGMutablePath()
            p3.move(to: CGPoint(x: 180, y: 96 + 26 * f))
            p3.addQuadCurve(
                to: CGPoint(x: 387, y: 107 + 13 * f),
                control: CGPoint(x: 309, y: 55 + 45 * f)
            )
            p3.addCurve(
                to: CGPoint(x: 615, y: 86 + 3 * f),
                control1: CGPoint(x: 467, y: 158 + 24 * f),
                control2: CGPoint(x: 542, y: 71 - 44 * f)
            )
            p3.addQuadCurve(
                to: CGPoint(x: 717, y: 71 + 47 * f),
                control: CGPoint(x: 664, y: 94 + 28 * f)
            )
            strokeFadePath(p3, hex: 0x45B1FF, alpha: i == 0 ? 0.62 : 0.12, lineWidth: i == 0 ? 0.82 : 0.42, glowBlur: i == 0 ? 3.5 : 0)
        }

        guard let cgImg = ctx.makeImage() else {
            return NSImage(size: NSSize(width: width, height: height))
        }
        return NSImage(cgImage: cgImg, size: NSSize(width: width, height: height))
    }

    private static func cgSRGB(_ hex: UInt32, _ alpha: CGFloat) -> CGColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, alpha])!
    }
}
