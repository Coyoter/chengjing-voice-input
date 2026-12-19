#!/usr/bin/env swift
import Foundation
import AppKit
import CoreGraphics

// Generates the 1024x1024 master vector icon and standard macOS AppIcon.icns (Spec §04.3.2).
// Deep marine background, five mint soundwave capsules, delicate upper-right starlight sparks, no text.

func cgSRGB(_ hex: UInt32, _ alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, alpha])!
}

func renderIconImage(pixelSize: Int) -> CGImage {
    let s = CGFloat(pixelSize)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    // Flip to top-left origin and scale from 1024 design space.
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: s / 1024.0, y: -s / 1024.0)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS standard icon inset (~100pt on 1024 canvas -> 824x824 rounded tile)
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Soft drop shadow outside tile
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: CGColor(gray: 0, alpha: 0.30))
    ctx.addPath(tilePath)
    ctx.setFillColor(cgSRGB(0x102F37))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to rounded tile
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // Deep marine diagonal gradient
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgSRGB(0x153B45), cgSRGB(0x102B34), cgSRGB(0x0B3845), cgSRGB(0x0E293A)] as CFArray,
        locations: [0.0, 0.38, 0.72, 1.0]
    )!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 924, y: 924), options: [])

    // Subtle upper-right cyan glow
    let auraGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgSRGB(0x28D8C8, 0.30), cgSRGB(0x13A2A9, 0.08), cgSRGB(0x13A2A9, 0.0)] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawRadialGradient(
        auraGrad,
        startCenter: CGPoint(x: 720, y: 270),
        startRadius: 0,
        endCenter: CGPoint(x: 720, y: 270),
        endRadius: 430,
        options: [.drawsAfterEndLocation]
    )

    // Delicate silk background wave arc behind the bars
    ctx.saveGState()
    ctx.setBlendMode(.plusLighter)
    for i in 0..<8 {
        let f = CGFloat(i) / 7.0
        let arc = CGMutablePath()
        arc.move(to: CGPoint(x: 90, y: 690 + 18 * f))
        arc.addCurve(
            to: CGPoint(x: 934, y: 310 - 28 * f),
            control1: CGPoint(x: 340, y: 760 - 65 * f),
            control2: CGPoint(x: 640, y: 250 + 75 * f)
        )
        ctx.addPath(arc)
        ctx.setStrokeColor(cgSRGB(0x56E0DB, i == 0 ? 0.24 : 0.08))
        ctx.setLineWidth(i == 0 ? 4.5 : 2.2)
        ctx.strokePath()
    }
    ctx.restoreGState()

    // Upper-right fine luminous spark dots
    let sparks: [(CGFloat, CGFloat, CGFloat, CGFloat, UInt32)] = [
        (742, 232, 10.5, 0.92, 0x8FF1D0),
        (788, 286, 6.2, 0.72, 0x77EBEA),
        (676, 206, 5.0, 0.60, 0x66BEFF),
        (812, 214, 4.2, 0.55, 0x8FF1D0),
        (718, 294, 3.8, 0.48, 0x77EBEA),
        (828, 336, 4.6, 0.52, 0x66BEFF),
        (652, 258, 3.2, 0.42, 0x8FF1D0)
    ]
    ctx.saveGState()
    ctx.setBlendMode(.plusLighter)
    for (sx, sy, sr, sa, hex) in sparks {
        let sparkGlow = CGGradient(
            colorsSpace: cs,
            colors: [cgSRGB(hex, sa * 0.7), cgSRGB(hex, 0.0)] as CFArray,
            locations: [0.0, 1.0]
        )!
        ctx.drawRadialGradient(
            sparkGlow,
            startCenter: CGPoint(x: sx, y: sy),
            startRadius: 0,
            endCenter: CGPoint(x: sx, y: sy),
            endRadius: sr * 3.4,
            options: []
        )
        ctx.setFillColor(cgSRGB(hex, sa))
        ctx.fillEllipse(in: CGRect(x: sx - sr, y: sy - sr, width: sr * 2, height: sr * 2))
    }
    ctx.restoreGState()

    // Five centered vertical mint soundwave capsules matching brand ratio [7, 16, 24, 16, 7]
    let ratios: [CGFloat] = [7, 16, 24, 16, 7]
    let barWidth: CGFloat = 58
    let gap: CGFloat = 38
    let totalW = barWidth * 5 + gap * 4
    let startX = 512.0 - totalW / 2.0
    let centerY: CGFloat = 518.0
    let maxBarH: CGFloat = 410.0

    let mintGrad = CGGradient(
        colorsSpace: cs,
        colors: [cgSRGB(0xA6FCE0), cgSRGB(0x8FF1D0), cgSRGB(0x52D9BE)] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!

    for (idx, r) in ratios.enumerated() {
        let h = maxBarH * (r / 24.0)
        let x = startX + CGFloat(idx) * (barWidth + gap)
        let y = centerY - h / 2.0
        let rect = CGRect(x: x, y: y, width: barWidth, height: h)
        let pill = CGPath(roundedRect: rect, cornerWidth: barWidth / 2.0, cornerHeight: barWidth / 2.0, transform: nil)

        // Soft luminous mint glow behind each capsule
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 26, color: cgSRGB(0x63F5DA, 0.42))
        ctx.addPath(pill)
        ctx.setFillColor(cgSRGB(0x8FF1D0))
        ctx.fillPath()
        ctx.restoreGState()

        // Crisp vertical gradient fill
        ctx.saveGState()
        ctx.addPath(pill)
        ctx.clip()
        ctx.drawLinearGradient(mintGrad, start: CGPoint(x: x, y: y), end: CGPoint(x: x, y: y + h), options: [])
        ctx.restoreGState()
    }

    // Subtle top specular rim inside tile
    ctx.addPath(tilePath)
    ctx.setStrokeColor(cgSRGB(0x8FF1D0, 0.22))
    ctx.setLineWidth(3.0)
    ctx.strokePath()

    ctx.restoreGState()
    return ctx.makeImage()!
}

func savePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 1)
    }
    try data.write(to: url, options: .atomic)
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: generate-icon.swift <output_dir>\n", stderr)
    exit(2)
}

let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
let iconsetDir = outDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
    let img = renderIconImage(pixelSize: px)
    try savePNG(img, to: iconsetDir.appendingPathComponent(name))
}

let master = renderIconImage(pixelSize: 1024)
try savePNG(master, to: outDir.appendingPathComponent("AppIcon-1024.png"))

let icnsURL = outDir.appendingPathComponent("AppIcon.icns")
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
if proc.terminationStatus != 0 {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}
try? FileManager.default.removeItem(at: iconsetDir)
print("Generated \(icnsURL.path) and AppIcon-1024.png")
