#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import QuartzCore

/// Generates the Furlr macOS app icon (`AppIcon.icns`) following macOS HIG:
/// - 1024x1024 transparent canvas with authentic `CALayer.cornerCurve = .continuous` 824x824 squircle
/// - Deep satin graphite-slate surface echoing Furlr's dimmed screen-freeze capture overlay
/// - Concentric crisp white viewfinder corner brackets echoing Furlr's menu bar `viewfinder` identity
/// - Clean macOS System Blue (`#007AFF`) capture frame with optical shutter ring + unfurling scroll cascade
///
/// Usage:
///   swiftc -module-cache-path /tmp/cmc scripts/generate_icon.swift -o /tmp/generate_icon
///   /tmp/generate_icon Sources/Furlr/Resources/AppIcon.icns [optional_preview_1024.png]

private let masterSize = 1024
private let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
private let tileRadius: CGFloat = 185.4

func makeContext(width: Int, height: Int) -> CGContext {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    return ctx
}

func makeContinuousMask(size: Int, rect: CGRect, cornerRadius: CGFloat) -> CGImage {
    let cs = CGColorSpaceCreateDeviceGray()
    let ctx = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8,
        bytesPerRow: size, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
    )!
    ctx.setFillColor(gray: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))

    let root = CALayer()
    root.frame = CGRect(x: 0, y: 0, width: size, height: size)
    root.backgroundColor = CGColor(gray: 0, alpha: 1)

    let tile = CALayer()
    tile.frame = rect
    tile.cornerRadius = cornerRadius
    tile.cornerCurve = .continuous
    tile.backgroundColor = CGColor(gray: 1, alpha: 1)
    root.addSublayer(tile)

    root.render(in: ctx)
    return ctx.makeImage()!
}

func drawLinearGradient(_ ctx: CGContext, colors: [CGColor], locations: [CGFloat], start: CGPoint, end: CGPoint) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locations)!
    ctx.drawLinearGradient(grad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func drawRadialGradient(_ ctx: CGContext, colors: [CGColor], locations: [CGFloat], center: CGPoint, radius: CGFloat) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locations)!
    ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
}

func renderMaskedShadow(size: Int, mask: CGImage, offset: CGSize, blur: CGFloat, color: CGColor) -> CGImage {
    let shapeCtx = makeContext(width: size, height: size)
    let full = CGRect(x: 0, y: 0, width: size, height: size)
    shapeCtx.clip(to: full, mask: mask)
    shapeCtx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    shapeCtx.fill(full)
    let silhouette = shapeCtx.makeImage()!

    let out = makeContext(width: size, height: size)
    out.saveGState()
    out.setShadow(offset: offset, blur: blur, color: color)
    out.draw(silhouette, in: full)
    out.restoreGState()
    return out.makeImage()!
}

func drawCleanInnerRim(
    _ ctx: CGContext,
    size: Int,
    rect: CGRect,
    cornerRadius: CGFloat,
    insetWidth: CGFloat,
    colors: [CGColor]
) {
    let full = CGRect(x: 0, y: 0, width: size, height: size)
    // Expand outer slightly so anti-aliased edge is clipped solely by the parent's exact squircle mask
    let innerRect = rect.insetBy(dx: insetWidth, dy: insetWidth)
    let innerMask = makeContinuousMask(size: size, rect: innerRect, cornerRadius: max(0, cornerRadius - insetWidth))

    let rimCtx = makeContext(width: size, height: size)
    drawLinearGradient(
        rimCtx, colors: colors, locations: [0.0, 0.45, 1.0],
        start: CGPoint(x: rect.midX, y: rect.maxY),
        end: CGPoint(x: rect.midX, y: rect.minY)
    )
    rimCtx.saveGState()
    rimCtx.clip(to: full, mask: innerMask)
    rimCtx.setBlendMode(.clear)
    rimCtx.fill(full)
    rimCtx.restoreGState()

    ctx.draw(rimCtx.makeImage()!, in: full)
}

func drawViewfinderBrackets(
    _ ctx: CGContext,
    rect: CGRect,
    armLength: CGFloat,
    cornerRadius: CGFloat,
    lineWidth: CGFloat,
    color: CGColor,
    shadowColor: CGColor
) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 20, color: shadowColor)
    ctx.setStrokeColor(color)
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let x0 = rect.minX, y0 = rect.minY, x1 = rect.maxX, y1 = rect.maxY
    let r = cornerRadius, a = armLength
    let path = CGMutablePath()

    // Top-Left
    path.move(to: CGPoint(x: x0, y: y1 - a))
    path.addLine(to: CGPoint(x: x0, y: y1 - r))
    path.addArc(tangent1End: CGPoint(x: x0, y: y1), tangent2End: CGPoint(x: x0 + r, y: y1), radius: r)
    path.addLine(to: CGPoint(x: x0 + a, y: y1))
    // Top-Right
    path.move(to: CGPoint(x: x1 - a, y: y1))
    path.addLine(to: CGPoint(x: x1 - r, y: y1))
    path.addArc(tangent1End: CGPoint(x: x1, y: y1), tangent2End: CGPoint(x: x1, y: y1 - r), radius: r)
    path.addLine(to: CGPoint(x: x1, y: y1 - a))
    // Bottom-Right
    path.move(to: CGPoint(x: x1, y: y0 + a))
    path.addLine(to: CGPoint(x: x1, y: y0 + r))
    path.addArc(tangent1End: CGPoint(x: x1, y: y0), tangent2End: CGPoint(x: x1 - r, y: y0), radius: r)
    path.addLine(to: CGPoint(x: x1 - a, y: y0))
    // Bottom-Left
    path.move(to: CGPoint(x: x0 + a, y: y0))
    path.addLine(to: CGPoint(x: x0 + r, y: y0))
    path.addArc(tangent1End: CGPoint(x: x0, y: y0), tangent2End: CGPoint(x: x0, y: y0 + r), radius: r)
    path.addLine(to: CGPoint(x: x0, y: y0 + a))

    ctx.addPath(path)
    ctx.strokePath()
    ctx.restoreGState()
}

func renderMasterIcon() -> CGImage {
    let full = CGRect(x: 0, y: 0, width: masterSize, height: masterSize)
    let ctx = makeContext(width: masterSize, height: masterSize)
    let tileMask = makeContinuousMask(size: masterSize, rect: tileRect, cornerRadius: tileRadius)

    // 1. Authentic macOS squircle drop shadow
    let dropShadow = renderMaskedShadow(
        size: masterSize,
        mask: tileMask,
        offset: CGSize(width: 0, height: -14),
        blur: 24,
        color: CGColor(red: 0.01, green: 0.04, blue: 0.11, alpha: 0.30)
    )
    ctx.draw(dropShadow, in: full)

    // 2. Interior surface (deep satin graphite-slate)
    let inner = makeContext(width: masterSize, height: masterSize)
    drawLinearGradient(
        inner,
        colors: [
            CGColor(red: 0.114, green: 0.153, blue: 0.212, alpha: 1.0), // #1D2736
            CGColor(red: 0.071, green: 0.098, blue: 0.141, alpha: 1.0), // #121924
            CGColor(red: 0.043, green: 0.063, blue: 0.094, alpha: 1.0)  // #0B1018
        ],
        locations: [0.0, 0.54, 1.0],
        start: CGPoint(x: 420, y: 924),
        end: CGPoint(x: 604, y: 100)
    )
    // Subtle ambient macOS System Blue illumination behind the capture frame
    drawRadialGradient(
        inner,
        colors: [
            CGColor(red: 0.04, green: 0.52, blue: 1.00, alpha: 0.24),
            CGColor(red: 0.00, green: 0.44, blue: 0.94, alpha: 0.09),
            CGColor(red: 0.00, green: 0.44, blue: 0.94, alpha: 0.0)
        ],
        locations: [0.0, 0.46, 1.0],
        center: CGPoint(x: 512, y: 536),
        radius: 420
    )

    // 3. Concentric Viewfinder Corner Brackets (mathematically aligned with outer Apple squircle)
    drawViewfinderBrackets(
        inner,
        rect: CGRect(x: 236, y: 236, width: 552, height: 552),
        armLength: 136,
        cornerRadius: 56,
        lineWidth: 42,
        color: CGColor(red: 0.985, green: 0.992, blue: 1.0, alpha: 0.98),
        shadowColor: CGColor(red: 0.01, green: 0.04, blue: 0.10, alpha: 0.40)
    )

    // 4. Clean non-overlapping Unfurling Scroll Cascade ("Furlr")
    //    Composite span y: 324..702 -> optical center = 513 (centered inside 1024 canvas)
    let scroll2Rect = CGRect(x: 398, y: 324, width: 228, height: 112)
    let scroll1Rect = CGRect(x: 360, y: 362, width: 304, height: 148)
    let mainRect    = CGRect(x: 322, y: 414, width: 380, height: 288)

    let scroll2Mask = makeContinuousMask(size: masterSize, rect: scroll2Rect, cornerRadius: 28)
    let scroll1Mask = makeContinuousMask(size: masterSize, rect: scroll1Rect, cornerRadius: 34)
    let mainMask    = makeContinuousMask(size: masterSize, rect: mainRect, cornerRadius: 44)

    // Layer 4a: Deepest unfurl sheet, cleanly masked out wherever scroll1 overlaps (no double-opacity X-ray edges!)
    let s2Ctx = makeContext(width: masterSize, height: masterSize)
    s2Ctx.saveGState()
    s2Ctx.clip(to: full, mask: scroll2Mask)
    drawLinearGradient(
        s2Ctx,
        colors: [
            CGColor(red: 0.14, green: 0.56, blue: 1.00, alpha: 0.26),
            CGColor(red: 0.36, green: 0.72, blue: 1.00, alpha: 0.18)
        ],
        locations: [0.0, 1.0],
        start: CGPoint(x: 512, y: scroll2Rect.maxY),
        end: CGPoint(x: 512, y: scroll2Rect.minY)
    )
    drawCleanInnerRim(
        s2Ctx, size: masterSize, rect: scroll2Rect, cornerRadius: 28, insetWidth: 2.5,
        colors: [
            CGColor(red: 0.84, green: 0.93, blue: 1.0, alpha: 0.12),
            CGColor(red: 0.84, green: 0.93, blue: 1.0, alpha: 0.20),
            CGColor(red: 0.84, green: 0.93, blue: 1.0, alpha: 0.30)
        ]
    )
    s2Ctx.restoreGState()
    // Cut out scroll1 region cleanly
    s2Ctx.saveGState()
    s2Ctx.clip(to: full, mask: scroll1Mask)
    s2Ctx.setBlendMode(.clear)
    s2Ctx.fill(full)
    s2Ctx.restoreGState()
    inner.draw(s2Ctx.makeImage()!, in: full)

    // Layer 4b: Primary unfurl sheet beneath the capture frame (soft elevation shadow + crisp bottom edge)
    let s1Shadow = renderMaskedShadow(
        size: masterSize,
        mask: scroll1Mask,
        offset: CGSize(width: 0, height: -8),
        blur: 16,
        color: CGColor(red: 0.01, green: 0.06, blue: 0.18, alpha: 0.34)
    )
    inner.draw(s1Shadow, in: full)

    let s1Ctx = makeContext(width: masterSize, height: masterSize)
    s1Ctx.saveGState()
    s1Ctx.clip(to: full, mask: scroll1Mask)
    drawLinearGradient(
        s1Ctx,
        colors: [
            CGColor(red: 0.06, green: 0.50, blue: 0.98, alpha: 0.50),
            CGColor(red: 0.28, green: 0.68, blue: 1.00, alpha: 0.42)
        ],
        locations: [0.0, 1.0],
        start: CGPoint(x: 512, y: scroll1Rect.maxY),
        end: CGPoint(x: 512, y: scroll1Rect.minY)
    )
    drawCleanInnerRim(
        s1Ctx, size: masterSize, rect: scroll1Rect, cornerRadius: 34, insetWidth: 3.0,
        colors: [
            CGColor(red: 0.86, green: 0.94, blue: 1.0, alpha: 0.16),
            CGColor(red: 0.86, green: 0.94, blue: 1.0, alpha: 0.32),
            CGColor(red: 0.86, green: 0.94, blue: 1.0, alpha: 0.48)
        ]
    )
    s1Ctx.restoreGState()
    // Cut out mainRect region cleanly
    s1Ctx.saveGState()
    s1Ctx.clip(to: full, mask: mainMask)
    s1Ctx.setBlendMode(.clear)
    s1Ctx.fill(full)
    s1Ctx.restoreGState()
    inner.draw(s1Ctx.makeImage()!, in: full)

    // Layer 4c: Primary macOS System Blue Capture Frame
    let mainShadow = renderMaskedShadow(
        size: masterSize,
        mask: mainMask,
        offset: CGSize(width: 0, height: -14),
        blur: 28,
        color: CGColor(red: 0.00, green: 0.26, blue: 0.68, alpha: 0.46)
    )
    inner.draw(mainShadow, in: full)

    let cardCtx = makeContext(width: masterSize, height: masterSize)
    drawLinearGradient(
        cardCtx,
        colors: [
            CGColor(red: 0.220, green: 0.631, blue: 1.000, alpha: 1.0), // #38A1FF
            CGColor(red: 0.000, green: 0.478, blue: 1.000, alpha: 1.0), // #007AFF (macOS System Blue)
            CGColor(red: 0.000, green: 0.333, blue: 0.800, alpha: 1.0)  // #0055CC
        ],
        locations: [0.0, 0.55, 1.0],
        start: CGPoint(x: mainRect.midX - 60, y: mainRect.maxY),
        end: CGPoint(x: mainRect.midX + 60, y: mainRect.minY)
    )
    drawRadialGradient(
        cardCtx,
        colors: [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.26),
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0)
        ],
        locations: [0.0, 1.0],
        center: CGPoint(x: mainRect.minX + 95, y: mainRect.maxY - 20),
        radius: 240
    )
    drawCleanInnerRim(
        cardCtx, size: masterSize, rect: mainRect, cornerRadius: 44, insetWidth: 3.5,
        colors: [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.58),
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16),
            CGColor(red: 0.76, green: 0.90, blue: 1.0, alpha: 0.36)
        ]
    )
    inner.saveGState()
    inner.clip(to: full, mask: mainMask)
    inner.draw(cardCtx.makeImage()!, in: full)
    inner.restoreGState()

    // 5. Crisp Optical Shutter / Focus Aperture Emblem inside the capture frame
    let c = CGPoint(x: mainRect.midX, y: mainRect.midY)
    inner.saveGState()
    inner.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.18))
    inner.fillEllipse(in: CGRect(x: c.x - 62, y: c.y - 62, width: 124, height: 124))

    inner.setShadow(
        offset: CGSize(width: 0, height: -4),
        blur: 10,
        color: CGColor(red: 0.00, green: 0.18, blue: 0.48, alpha: 0.36)
    )
    inner.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98))
    inner.setLineWidth(20)
    inner.addEllipse(in: CGRect(x: c.x - 64, y: c.y - 64, width: 128, height: 128))
    inner.strokePath()

    inner.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98))
    inner.fillEllipse(in: CGRect(x: c.x - 24, y: c.y - 24, width: 48, height: 48))
    inner.restoreGState()

    // 6. Subtle specular inner rim on outer Apple squircle (clipped strictly by tileMask)
    drawCleanInnerRim(
        inner, size: masterSize, rect: tileRect, cornerRadius: tileRadius, insetWidth: 4.0,
        colors: [
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.30),
            CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.07),
            CGColor(red: 0.48, green: 0.76, blue: 1.0, alpha: 0.22)
        ]
    )

    // 7. Composite final masked squircle over drop shadow
    ctx.saveGState()
    ctx.clip(to: full, mask: tileMask)
    ctx.draw(inner.makeImage()!, in: full)
    ctx.restoreGState()

    return ctx.makeImage()!
}

func downsample(_ master: CGImage, to size: Int) -> CGImage {
    if size == master.width { return master }
    let ctx = makeContext(width: size, height: size)
    ctx.draw(master, in: CGRect(x: 0, y: 0, width: size, height: size))
    return ctx.makeImage()!
}

func encodePNG(_ image: CGImage) throws -> Data {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "GenerateIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    return data
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

func buildICNS(from master: CGImage) throws -> Data {
    // Standard Apple ICNS PNG chunks covering 16px..1024px (1x and 2x Retina)
    let chunks: [(String, Int)] = [
        ("icp4", 16),   // 16x16 @1x
        ("ic11", 32),   // 16x16 @2x
        ("icp5", 32),   // 32x32 @1x
        ("ic12", 64),   // 32x32 @2x
        ("ic07", 128),  // 128x128 @1x
        ("ic13", 256),  // 128x128 @2x
        ("ic08", 256),  // 256x256 @1x
        ("ic14", 512),  // 256x256 @2x
        ("ic09", 512),  // 512x512 @1x
        ("ic10", 1024)  // 512x512 @2x
    ]

    var pngCache: [Int: Data] = [:]
    var body = Data()

    for (fourCC, px) in chunks {
        let pngData: Data
        if let cached = pngCache[px] {
            pngData = cached
        } else {
            let encoded = try encodePNG(downsample(master, to: px))
            pngCache[px] = encoded
            pngData = encoded
        }
        let tagBytes = Array(fourCC.utf8)
        precondition(tagBytes.count == 4)
        body.append(contentsOf: tagBytes)
        appendUInt32BE(UInt32(8 + pngData.count), to: &body)
        body.append(pngData)
    }

    var icns = Data()
    icns.append(contentsOf: Array("icns".utf8))
    appendUInt32BE(UInt32(8 + body.count), to: &icns)
    icns.append(body)
    return icns
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: generate_icon <output.icns> [optional_preview_1024.png]\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: args[1])
let previewPNG = args.count >= 3 ? URL(fileURLWithPath: args[2]) : nil

let master = renderMasterIcon()

if let previewPNG {
    try FileManager.default.createDirectory(at: previewPNG.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encodePNG(master).write(to: previewPNG)
}

try FileManager.default.createDirectory(at: outputICNS.deletingLastPathComponent(), withIntermediateDirectories: true)
let icnsData = try buildICNS(from: master)
try icnsData.write(to: outputICNS)

print("Generated \(outputICNS.path) (\(icnsData.count) bytes)")
