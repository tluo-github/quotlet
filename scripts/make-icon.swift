// 在仓库根目录运行 swift scripts/make-icon.swift 生成知量 A 款应用图标。
// 加 --candidates 输出目录 可单独生成三款候选和对比图。
import AppKit

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

func canvas(_ width: Int, _ height: Int) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func save(_ image: CGImage, _ name: String, in output: URL) throws {
    let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    try png.write(to: output.appendingPathComponent(name + ".png"))
}

// 渐变在同一坐标系里铺开，让分开的刻度也能接上颜色。
func spectrum(_ c: CGContext) {
    let base = CGGradient(colorsSpace: space, colors: [color(0x548EF4), color(0x75D3B5),
        color(0xFFBE69), color(0xF56B79)] as CFArray, locations: [0, 0.38, 0.66, 1])!
    c.drawLinearGradient(base, start: CGPoint(x: 268, y: 685), end: CGPoint(x: 758, y: 389),
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    func glow(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ rgb: Int, _ opacity: CGFloat) {
        let p = CGPoint(x: x, y: y)
        let g = CGGradient(colorsSpace: space, colors: [color(rgb, opacity), color(rgb, 0)] as CFArray, locations: nil)!
        c.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: radius, options: [])
    }
    glow(286, 365, 370, 0x549BF9, 0.92)
    glow(508, 748, 220, 0x91DEC2, 0.84)
    glow(720, 636, 240, 0xFFCD73, 0.95)
    glow(630, 338, 220, 0xF96977, 0.87)
    glow(486, 535, 164, 0xFFF8EC, 0.58)
}

// 水滴形指针，圆心与尖端相切过渡。
func needle(_ c: CGContext, length: CGFloat) {
    c.saveGState()
    c.translateBy(x: 502, y: 452)
    c.rotate(by: .pi / 4)
    c.addArc(center: .zero, radius: 76, startAngle: 1.25, endAngle: -1.25, clockwise: false)
    c.addQuadCurve(to: CGPoint(x: length, y: 0), control: CGPoint(x: length, y: -16))
    c.addQuadCurve(to: CGPoint(x: 24, y: 72), control: CGPoint(x: length, y: 16))
    c.closePath()
    c.restoreGState()
}

func icon(_ variant: String) -> CGImage {
    let c = canvas(1024, 1024)
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 25, color: color(0x101527, 0.19))
    c.addPath(tile)
    c.setFillColor(color(0xFFFFFF))
    c.fillPath()
    c.restoreGState()
    c.addPath(tile)
    c.clip()
    let white = CGGradient(colorsSpace: space, colors: [color(0xFFFFFF), color(0xF9FAFC)] as CFArray, locations: nil)!
    c.drawLinearGradient(white, start: CGPoint(x: 512, y: 820), end: CGPoint(x: 512, y: 100), options: [])
    c.setLineCap(.round)
    if variant == "B" { c.translateBy(x: 0, y: -20) }
    let center = CGPoint(x: 512, y: 473)
    switch variant {
    case "A":
        c.addArc(center: center, radius: 237, startAngle: -.pi / 4, endAngle: 5 * .pi / 4, clockwise: false)
        c.setLineWidth(101)
        c.replacePathWithStrokedPath()
    case "B":
        for i in -4...4 {
            let angle = CGFloat(i) * .pi / 6
            func point(_ radius: CGFloat) -> CGPoint {
                CGPoint(x: center.x + radius * sin(angle), y: center.y + radius * cos(angle))
            }
            c.move(to: point(i.isMultiple(of: 2) ? 190 : 219))
            c.addLine(to: point(258))
        }
        c.setLineWidth(69)
        c.replacePathWithStrokedPath()
    default:
        // 实心表盘，指针留白，底部的圆弧向上收。
        c.addArc(center: center, radius: 286, startAngle: -0.62, endAngle: .pi + 0.62, clockwise: false)
        c.addCurve(to: CGPoint(x: 372, y: 286), control1: CGPoint(x: 302, y: 274), control2: CGPoint(x: 333, y: 273))
        c.addQuadCurve(to: CGPoint(x: 652, y: 286), control: CGPoint(x: 512, y: 332))
        c.addCurve(to: CGPoint(x: 512 + 286 * cos(0.62), y: 473 - 286 * sin(0.62)),
                   control1: CGPoint(x: 691, y: 273), control2: CGPoint(x: 722, y: 274))
        c.closePath()
    }
    c.clip()
    spectrum(c)
    c.resetClip()
    needle(c, length: variant == "C" ? 243 : 161)
    c.clip()
    if variant == "C" {
        c.setFillColor(color(0xFDFEFF))
        c.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    } else {
        let g = CGGradient(colorsSpace: space, colors: [color(0xF3677B), color(0xFFB560)] as CFArray, locations: nil)!
        c.drawLinearGradient(g, start: CGPoint(x: 451, y: 403), end: CGPoint(x: 628, y: 578),
                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    return c.makeImage()!
}

func candidates(in output: URL) throws {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let board = canvas(1600, 666)
    board.setFillColor(color(0xEFF1F5))
    board.fill(CGRect(x: 0, y: 0, width: 1600, height: 666))
    board.setFillColor(color(0x24272E))
    board.fill(CGRect(x: 0, y: 0, width: 1600, height: 116))
    board.interpolationQuality = .high
    NSGraphicsContext.current = NSGraphicsContext(cgContext: board, flipped: false)
    let current = NSImage(contentsOfFile: "Resources/AppIcon.icns")!
    for (index, title) in ["现用", "A   圆弧", "B   刻度", "C   留白"].enumerated() {
        let key = String(title.prefix(1))
        let image = index == 0 ? current.cgImage(forProposedRect: nil, context: nil, hints: nil)! : icon(key)
        if index > 0 { try save(image, "知量-" + key, in: output) }
        let x = CGFloat(200 + index * 400)
        func draw(_ offset: CGFloat, _ y: CGFloat, _ side: CGFloat) {
            board.draw(image, in: CGRect(x: x + offset - side / 2, y: y - side / 2, width: side, height: side))
        }
        draw(0, 478, 376)
        for y: CGFloat in [58, 179] {
            draw(-64, y, 96)
            draw(30, y, 48)
            draw(95, y, 32)
        }
        let label = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 26, weight: .medium), .foregroundColor: NSColor(white: 0.18, alpha: 1)])
        label.draw(at: CGPoint(x: x - label.size().width / 2, y: 248))
    }
    try save(board.makeImage()!, "知量-图标对比", in: output)
}

// 同一张原图缩放到各平台尺寸，保留透明边和阴影。
func png(_ image: CGImage, size: Int) -> Data {
    let c = canvas(size, size)
    c.interpolationQuality = .high
    c.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

func writeMacIcon(_ image: CGImage) throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".iconset")
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    for base in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let suffix = scale == 1 ? "" : "@2x"
            let name = "icon_\(base)x\(base)\(suffix).png"
            try png(image, size: base * scale).write(to: folder.appendingPathComponent(name))
        }
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    p.arguments = ["-c", "icns", folder.path, "-o", "Resources/AppIcon.icns"]
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

func writeWindowsIcons(_ image: CGImage) throws {
    let folder = URL(fileURLWithPath: "windows/src-tauri/icons", isDirectory: true)
    for (name, size) in [("32x32", 32), ("128x128", 128), ("128x128@2x", 256), ("icon", 512)] {
        try png(image, size: size).write(to: folder.appendingPathComponent(name + ".png"))
    }
    try png(image, size: 128).write(to: URL(fileURLWithPath: "windows/ui/assets/icon.png"))

    // ICO 的目录每项 16 字节，宽高为 0 表示 256，偏移量从文件开头算起。
    let sizes = [16, 32, 48, 64, 128, 256]
    var directory = Data([0, 0, 1, 0, UInt8(sizes.count), 0])
    let headerSize = directory.count + sizes.count * 16
    var payload = Data()
    for size in sizes {
        let bytes = png(image, size: size)
        let side = UInt8(truncatingIfNeeded: size)
        directory.append(contentsOf: [side, side, 0, 0, 1, 0, 32, 0])
        for value in [bytes.count, headerSize + payload.count] {
            withUnsafeBytes(of: UInt32(value).littleEndian) { directory.append(contentsOf: $0) }
        }
        payload.append(bytes)
    }
    try (directory + payload).write(to: folder.appendingPathComponent("icon.ico"))
}

let args = CommandLine.arguments
if args.count == 1 {
    let selected = icon("A")
    try writeMacIcon(selected)
    try png(selected, size: 256).write(to: URL(fileURLWithPath: "docs/icon.png"))
    try writeWindowsIcons(selected)
} else if args.count == 3 && args[1] == "--candidates" {
    try candidates(in: URL(fileURLWithPath: args[2], isDirectory: true))
} else {
    print("用法：swift scripts/make-icon.swift [--candidates 输出目录]")
    exit(1)
}
