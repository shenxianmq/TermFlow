#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// MARK: - 图标几何参数（遵循 macOS 应用图标视觉尺寸规范）
// 画布 1024x1024，四周透明安全边距 92px（8.98%，约 9%），可见主体 plate 840x840，圆角半径 188px。
private let canvasSize: CGFloat = 1024
private let plateInset: CGFloat = 92
private let plateSize: CGFloat = canvasSize - plateInset * 2 // 840
private let plateCornerRadius: CGFloat = 188

private func makeIconCGImage(pixelSize: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue
    ) else {
        fatalError("无法创建 CGContext（尺寸 \(pixelSize)）")
    }

    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)

    let scale = CGFloat(pixelSize) / canvasSize
    ctx.scaleBy(x: scale, y: scale)

    // 1. 主圆角矩形 Plate（全程保持 platePath clip，保证零外阴影、零溢出像素）
    let plateRect = CGRect(x: plateInset, y: plateInset, width: plateSize, height: plateSize)
    let platePath = CGPath(
        roundedRect: plateRect,
        cornerWidth: plateCornerRadius,
        cornerHeight: plateCornerRadius,
        transform: nil
    )

    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.clip()

    // 深海蓝渐变底板（#13264A -> #0C1830 -> #070E1D）
    let bgColors = [
        CGColor(colorSpace: colorSpace, components: [0.075, 0.149, 0.290, 1.0])!, // #13264A
        CGColor(colorSpace: colorSpace, components: [0.047, 0.094, 0.188, 1.0])!, // #0C1830
        CGColor(colorSpace: colorSpace, components: [0.027, 0.055, 0.114, 1.0])!  // #070E1D
    ] as CFArray
    let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.54, 1.0])!
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: plateRect.minX + 80, y: plateRect.maxY),
        end: CGPoint(x: plateRect.maxX - 40, y: plateRect.minY),
        options: []
    )

    // 左上柔和纯蓝环境光晕（仅在 plate 内部）
    let topGlowColors = [
        CGColor(colorSpace: colorSpace, components: [0.231, 0.510, 0.965, 0.30])!, // #3B82F6 @ 30%
        CGColor(colorSpace: colorSpace, components: [0.231, 0.510, 0.965, 0.0])!
    ] as CFArray
    let topGlowGradient = CGGradient(colorsSpace: colorSpace, colors: topGlowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        topGlowGradient,
        startCenter: CGPoint(x: canvasSize * 0.34, y: plateRect.maxY - 90),
        startRadius: 0,
        endCenter: CGPoint(x: canvasSize * 0.42, y: plateRect.maxY - 140),
        endRadius: 560,
        options: []
    )

    // 右下青蓝流光环境反光
    let bottomGlowColors = [
        CGColor(colorSpace: colorSpace, components: [0.220, 0.741, 0.973, 0.22])!, // #38BDF8 @ 22%
        CGColor(colorSpace: colorSpace, components: [0.220, 0.741, 0.973, 0.0])!
    ] as CFArray
    let bottomGlowGradient = CGGradient(colorsSpace: colorSpace, colors: bottomGlowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        bottomGlowGradient,
        startCenter: CGPoint(x: plateRect.maxX - 150, y: plateRect.minY + 170),
        startRadius: 0,
        endCenter: CGPoint(x: plateRect.maxX - 150, y: plateRect.minY + 170),
        endRadius: 420,
        options: []
    )

    // 渐变玻璃内切边（上微亮、下隐去）
    ctx.saveGState()
    let rimRect = plateRect.insetBy(dx: 2.5, dy: 2.5)
    let rimPath = CGPath(
        roundedRect: rimRect,
        cornerWidth: plateCornerRadius - 2.5,
        cornerHeight: plateCornerRadius - 2.5,
        transform: nil
    )
    let strokedRim = rimPath.copy(
        strokingWithWidth: 5,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )
    ctx.addPath(strokedRim)
    ctx.clip()
    let rimGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            CGColor(colorSpace: colorSpace, components: [0.749, 0.859, 0.996, 0.34])!, // #BFDBFE @ 34%
            CGColor(colorSpace: colorSpace, components: [0.376, 0.647, 0.980, 0.14])!, // #60A5FA @ 14%
            CGColor(colorSpace: colorSpace, components: [0.220, 0.741, 0.973, 0.10])!  // #38BDF8 @ 10%
        ] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        rimGradient,
        start: CGPoint(x: canvasSize * 0.5, y: plateRect.maxY),
        end: CGPoint(x: canvasSize * 0.5, y: plateRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 2. 发光终端提示符 `>_`（直接落在单一主底板上）
    // 2a. 提示符 `>` 柔和外发光
    let chevronPath = CGMutablePath()
    chevronPath.move(to: CGPoint(x: 288, y: 716))
    chevronPath.addLine(to: CGPoint(x: 462, y: 590))
    chevronPath.addLine(to: CGPoint(x: 288, y: 464))

    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: 36,
        color: CGColor(colorSpace: colorSpace, components: [0.231, 0.510, 0.965, 0.85])! // #3B82F6 @ 85%
    )
    ctx.addPath(chevronPath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.576, 0.773, 0.992, 1.0])!) // #93C5FD
    ctx.setLineWidth(60)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // 2b. 提示符 `>` 锐利高光前景
    ctx.saveGState()
    ctx.addPath(chevronPath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.957, 0.973, 1.0, 1.0])!) // #F4F8FF
    ctx.setLineWidth(44)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // 2c. 终端光标 `_`
    let cursorRect = CGRect(x: 522, y: 452, width: 196, height: 50)
    let cursorPath = CGPath(roundedRect: cursorRect, cornerWidth: 25, cornerHeight: 25, transform: nil)
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: 28,
        color: CGColor(colorSpace: colorSpace, components: [0.220, 0.741, 0.973, 0.85])!
    )
    ctx.addPath(cursorPath)
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.510, 0.847, 1.0, 1.0])!) // #82D8FF
    ctx.fillPath()
    ctx.restoreGState()

    // 3. 灵动流光弧线（Flow Accent）
    let flowPath = CGMutablePath()
    flowPath.move(to: CGPoint(x: 268, y: 318))
    flowPath.addCurve(
        to: CGPoint(x: 756, y: 322),
        control1: CGPoint(x: 412, y: 230),
        control2: CGPoint(x: 610, y: 410)
    )

    // 3a. 流光柔光底层
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: 26,
        color: CGColor(colorSpace: colorSpace, components: [0.220, 0.741, 0.973, 0.55])!
    )
    ctx.addPath(flowPath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.231, 0.510, 0.965, 0.45])!) // #3B82F6 @ 45%
    ctx.setLineWidth(36)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // 3b. 流光渐变主体
    ctx.saveGState()
    let strokedFlow = flowPath.copy(
        strokingWithWidth: 34,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 4
    )
    ctx.addPath(strokedFlow)
    ctx.clip()

    let flowColors = [
        CGColor(colorSpace: colorSpace, components: [0.145, 0.388, 0.922, 0.96])!, // #2563EB
        CGColor(colorSpace: colorSpace, components: [0.231, 0.510, 0.965, 1.0])!,  // #3B82F6
        CGColor(colorSpace: colorSpace, components: [0.220, 0.741, 0.973, 1.0])!   // #38BDF8
    ] as CFArray
    let flowGradient = CGGradient(colorsSpace: colorSpace, colors: flowColors, locations: [0.0, 0.48, 1.0])!
    ctx.drawLinearGradient(
        flowGradient,
        start: CGPoint(x: 250, y: 320),
        end: CGPoint(x: 774, y: 320),
        options: []
    )
    ctx.restoreGState()

    // 3c. Flow 末端节点高光
    let nodeCenter = CGPoint(x: 756, y: 322)
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: 24,
        color: CGColor(colorSpace: colorSpace, components: [0.220, 0.741, 0.973, 0.95])!
    )
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.910, 0.969, 1.0, 1.0])!)
    ctx.addArc(center: nodeCenter, radius: 20, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.fillPath()
    ctx.restoreGState()

    // 释放外层 plate clip
    ctx.restoreGState()

    guard let image = ctx.makeImage() else {
        fatalError("无法生成 CGImage")
    }
    return image
}

private func writePNG(_ cgImage: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: cgImage.width, height: cgImage.height)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "TermFlowIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "PNG 编码失败"])
    }
    try pngData.write(to: url)
}

// MARK: - 主流程
let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
let packagingDir = scriptURL.deletingLastPathComponent()
let defaultICNS = packagingDir.appendingPathComponent("TermFlow.icns")

let outputICNS: URL
if let customPath = CommandLine.arguments.dropFirst().first, !customPath.isEmpty {
    outputICNS = URL(fileURLWithPath: customPath).standardizedFileURL
} else {
    outputICNS = defaultICNS
}

let fileManager = FileManager.default
let tempDir = fileManager.temporaryDirectory.appendingPathComponent("TermFlowIcon-\(UUID().uuidString)", isDirectory: true)
let iconsetDir = tempDir.appendingPathComponent("TermFlow.iconset", isDirectory: true)

defer {
    try? fileManager.removeItem(at: tempDir)
}

do {
    try fileManager.createDirectory(at: outputICNS.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fileManager.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

    let specs: [(name: String, pixels: Int)] = [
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

    for spec in specs {
        let image = makeIconCGImage(pixelSize: spec.pixels)
        try writePNG(image, to: iconsetDir.appendingPathComponent(spec.name))
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconsetDir.path, "-o", outputICNS.path]

    let stderrPipe = Pipe()
    process.standardError = stderrPipe
    try process.run()
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8) ?? "未知错误"
        fputs("iconutil 执行失败：\(errText)\n", stderr)
        exit(1)
    }

    print("已生成图标：\(outputICNS.path)")
} catch {
    fputs("生成图标失败：\(error.localizedDescription)\n", stderr)
    exit(1)
}
