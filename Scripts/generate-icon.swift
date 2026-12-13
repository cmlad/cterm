#!/usr/bin/env swift
// Generates the 1024x1024 macOS app icon PNG for cterm.
// Usage: ./Scripts/generate-icon.swift [output-path]
// Default output: <repo-root>/cterm-icon.png

import AppKit
import CoreGraphics
import Foundation
import SwiftUI

let size = 1024
let canvas = CGFloat(size)

func squirclePath(in rect: CGRect, radius: CGFloat) -> CGPath {
    RoundedRectangle(cornerRadius: radius, style: .continuous)
        .path(in: rect)
        .cgPath
}

func color(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, alpha])!
}

func makeGradient(_ stops: [(CGFloat, UInt32, CGFloat)]) -> CGGradient {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let colors = stops.map { color($0.1, alpha: $0.2) } as CFArray
    let locs = stops.map { $0.0 }
    return CGGradient(colorsSpace: cs, colors: colors, locations: locs)!
}

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fatalError("Failed to create CGContext")
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

// macOS Big Sur+ icon metrics: 824x824 centered inside 1024x1024, continuous radius 185.4
let inset: CGFloat = 100.0
let outerRect = CGRect(x: inset, y: inset, width: canvas - 2 * inset, height: canvas - 2 * inset)
let outerRadius: CGFloat = 185.4
let outerPath = squirclePath(in: outerRect, radius: outerRadius)

let bezelWidth: CGFloat = 46.0
let innerRect = outerRect.insetBy(dx: bezelWidth, dy: bezelWidth)
let innerRadius: CGFloat = outerRadius - bezelWidth
let innerPath = squirclePath(in: innerRect, radius: innerRadius)

// 1. Two-pass macOS drop shadow (ambient + contact)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: color(0x000000, alpha: 0.36))
ctx.addPath(outerPath)
ctx.setFillColor(color(0x101216, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -5), blur: 10, color: color(0x000000, alpha: 0.28))
ctx.addPath(outerPath)
ctx.setFillColor(color(0x101216, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

// 2. Sculpted machined chrome bezel
ctx.saveGState()
ctx.addPath(outerPath)
ctx.clip()

let chromeBase = makeGradient([
    (0.00, 0xFFFFFF, 1.0),
    (0.03, 0xF7F9FC, 1.0),
    (0.14, 0xDDE2E9, 1.0),
    (0.32, 0xB4BCC7, 1.0),
    (0.49, 0x7A828F, 1.0),
    (0.55, 0x626A76, 1.0),
    (0.68, 0x8F98A5, 1.0),
    (0.84, 0xCFD5DE, 1.0),
    (0.94, 0xDCE1E8, 1.0),
    (0.98, 0x9CA4B0, 1.0),
    (1.00, 0x5E6570, 1.0),
])
ctx.drawLinearGradient(
    chromeBase,
    start: CGPoint(x: canvas / 2, y: outerRect.maxY),
    end: CGPoint(x: canvas / 2, y: outerRect.minY),
    options: []
)

let chromeSheen = makeGradient([
    (0.00, 0xFFFFFF, 0.42),
    (0.22, 0xFFFFFF, 0.12),
    (0.45, 0x000000, 0.10),
    (0.65, 0xFFFFFF, 0.00),
    (0.84, 0xFFFFFF, 0.18),
    (1.00, 0xFFFFFF, 0.30),
])
ctx.drawLinearGradient(
    chromeSheen,
    start: CGPoint(x: outerRect.minX, y: outerRect.maxY),
    end: CGPoint(x: outerRect.maxX, y: outerRect.minY),
    options: []
)

let topLeftGlint = makeGradient([
    (0.00, 0xFFFFFF, 0.45),
    (0.45, 0xFFFFFF, 0.12),
    (1.00, 0xFFFFFF, 0.00),
])
ctx.drawRadialGradient(
    topLeftGlint,
    startCenter: CGPoint(x: outerRect.minX + 115, y: outerRect.maxY - 95),
    startRadius: 0,
    endCenter: CGPoint(x: outerRect.minX + 115, y: outerRect.maxY - 95),
    endRadius: 230,
    options: []
)

let botRightGlint = makeGradient([
    (0.00, 0xFFFFFF, 0.30),
    (0.50, 0xFFFFFF, 0.08),
    (1.00, 0xFFFFFF, 0.00),
])
ctx.drawRadialGradient(
    botRightGlint,
    startCenter: CGPoint(x: outerRect.maxX - 120, y: outerRect.minY + 100),
    startRadius: 0,
    endCenter: CGPoint(x: outerRect.maxX - 120, y: outerRect.minY + 100),
    endRadius: 220,
    options: []
)

let sideVignette = makeGradient([
    (0.00, 0x161A20, 0.24),
    (0.05, 0xFFFFFF, 0.14),
    (0.14, 0xFFFFFF, 0.00),
    (0.86, 0xFFFFFF, 0.00),
    (0.95, 0xFFFFFF, 0.14),
    (1.00, 0x161A20, 0.24),
])
ctx.drawLinearGradient(
    sideVignette,
    start: CGPoint(x: outerRect.minX, y: canvas / 2),
    end: CGPoint(x: outerRect.maxX, y: canvas / 2),
    options: []
)

let outerBevelRect = outerRect.insetBy(dx: 3.0, dy: 3.0)
let outerBevelPath = squirclePath(in: outerBevelRect, radius: outerRadius - 3.0)
ctx.saveGState()
ctx.addPath(outerBevelPath)
ctx.setLineWidth(6.0)
ctx.replacePathWithStrokedPath()
ctx.clip()
let outerBevelGrad = makeGradient([
    (0.00, 0xFFFFFF, 0.98),
    (0.16, 0xFFFFFF, 0.55),
    (0.45, 0xFFFFFF, 0.10),
    (0.82, 0x000000, 0.16),
    (1.00, 0x000000, 0.42),
])
ctx.drawLinearGradient(
    outerBevelGrad,
    start: CGPoint(x: canvas / 2, y: outerRect.maxY),
    end: CGPoint(x: canvas / 2, y: outerRect.minY),
    options: []
)
ctx.restoreGState()

let hairlineRect = outerRect.insetBy(dx: 0.75, dy: 0.75)
ctx.addPath(squirclePath(in: hairlineRect, radius: outerRadius - 0.75))
ctx.setStrokeColor(color(0x000000, alpha: 0.26))
ctx.setLineWidth(1.5)
ctx.strokePath()

// 3. Recessed inner chamfer ring
let chamferOuterRect = innerRect.insetBy(dx: -8.5, dy: -8.5)
let chamferOuterPath = squirclePath(in: chamferOuterRect, radius: innerRadius + 8.5)
ctx.saveGState()
ctx.addPath(chamferOuterPath)
ctx.clip()
let chamferGrad = makeGradient([
    (0.00, 0x16191E, 1.0),
    (0.10, 0x2F343D, 1.0),
    (0.42, 0x5B626D, 1.0),
    (0.78, 0xB8C0CA, 1.0),
    (0.93, 0xF2F5F9, 1.0),
    (1.00, 0xFFFFFF, 1.0),
])
ctx.drawLinearGradient(
    chamferGrad,
    start: CGPoint(x: canvas / 2, y: chamferOuterRect.maxY),
    end: CGPoint(x: canvas / 2, y: chamferOuterRect.minY),
    options: []
)
ctx.restoreGState()

let seamRect = innerRect.insetBy(dx: -2.0, dy: -2.0)
ctx.addPath(squirclePath(in: seamRect, radius: innerRadius + 2.0))
ctx.setFillColor(color(0x000000, alpha: 0.95))
ctx.fillPath()

ctx.restoreGState() // end outerPath clip

// 4. Deep black recessed terminal screen
ctx.saveGState()
ctx.addPath(innerPath)
ctx.clip()

let screenBase = makeGradient([
    (0.00, 0x040507, 1.0),
    (0.32, 0x010102, 1.0),
    (0.75, 0x050608, 1.0),
    (1.00, 0x0E1014, 1.0),
])
ctx.drawLinearGradient(
    screenBase,
    start: CGPoint(x: canvas / 2, y: innerRect.maxY),
    end: CGPoint(x: canvas / 2, y: innerRect.minY),
    options: []
)

let glassSheen = makeGradient([
    (0.00, 0xFFFFFF, 0.08),
    (0.28, 0xFFFFFF, 0.028),
    (0.54, 0xFFFFFF, 0.00),
])
ctx.drawLinearGradient(
    glassSheen,
    start: CGPoint(x: innerRect.minX + 30, y: innerRect.maxY),
    end: CGPoint(x: innerRect.maxX - 90, y: innerRect.minY + 190),
    options: []
)

let topRecessShadow = makeGradient([
    (0.00, 0x000000, 0.85),
    (0.045, 0x000000, 0.28),
    (0.11, 0x000000, 0.00),
])
ctx.drawLinearGradient(
    topRecessShadow,
    start: CGPoint(x: canvas / 2, y: innerRect.maxY),
    end: CGPoint(x: canvas / 2, y: innerRect.minY),
    options: []
)

// 5. Prompt mark: "> _"
let screenLeft = innerRect.minX
let screenTop = innerRect.maxY

let promptX = screenLeft + 100.0
let promptTopY = screenTop - 122.0
let strokeW: CGFloat = 34.0
let glyphH: CGFloat = 164.0
let promptMidY = promptTopY - glyphH / 2.0
let promptBotY = promptTopY - glyphH

func buildPromptShape() -> CGPath {
    let combined = CGMutablePath()

    let chevLeft = promptX
    let chevW: CGFloat = 104.0
    let chevHalfH: CGFloat = 68.0
    let chevPath = CGMutablePath()
    chevPath.move(to: CGPoint(x: chevLeft, y: promptMidY + chevHalfH))
    chevPath.addLine(to: CGPoint(x: chevLeft + chevW, y: promptMidY))
    chevPath.addLine(to: CGPoint(x: chevLeft, y: promptMidY - chevHalfH))
    combined.addPath(chevPath.copy(
        strokingWithWidth: strokeW,
        lineCap: .butt,
        lineJoin: .miter,
        miterLimit: 4.0
    ))

    let underLeft = chevLeft + chevW + 84.0
    let underW: CGFloat = 140.0
    let underH: CGFloat = strokeW
    let underRect = CGRect(x: underLeft, y: promptBotY - 10.0, width: underW, height: underH)
    combined.addPath(CGPath(roundedRect: underRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil))

    return combined
}

let promptPath = buildPromptShape()

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 11, color: color(0xFFFFFF, alpha: 0.14))
ctx.addPath(promptPath)
ctx.setFillColor(color(0xEDF1F6, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(promptPath)
ctx.clip()
let glyphGrad = makeGradient([
    (0.00, 0xFFFFFF, 1.0),
    (0.45, 0xF0F3F8, 1.0),
    (1.00, 0xB8C0CC, 1.0),
])
ctx.drawLinearGradient(
    glyphGrad,
    start: CGPoint(x: 0, y: promptTopY + 14),
    end: CGPoint(x: 0, y: promptBotY - 28),
    options: []
)
ctx.restoreGState()

ctx.restoreGState() // end innerPath clip

guard let cgImage = ctx.makeImage() else {
    fatalError("Failed to make CGImage")
}
let rep = NSBitmapImageRep(cgImage: cgImage)
rep.size = NSSize(width: size, height: size)
guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fatalError("Failed to encode PNG")
}

let outURL: URL
if CommandLine.arguments.count > 1 {
    outURL = URL(fileURLWithPath: CommandLine.arguments[1])
} else {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    outURL = repoRoot.appendingPathComponent("cterm-icon.png")
}

try FileManager.default.createDirectory(
    at: outURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
try pngData.write(to: outURL)
print("Wrote \(outURL.path) (\(size)x\(size), \(pngData.count) bytes)")
