// 生成应用图标：swift Tools/MakeIcon.swift <输出 .icns 路径>
// 设计：深蓝圆角方形底板上，一条“柱面全景”形状的透镜状长条，由三张照片拼接而成（细缝即接缝），
// 画面为黄昏海湾：蓝紫到橙色的天空、地平线落日、楼群剪影与海面倒影。
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let srgb = CGColorSpace(name: CGColorSpace.displayP3)!
/// 阴影参数按设备像素计算、不随 CTM 缩放，渲染各尺寸时按此比例换算
var shadowScale: CGFloat = 1

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: srgb, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, a])!
}

func gradient(_ stops: [(CGFloat, UInt32, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: srgb, colors: stops.map { color($0.1, $0.2) } as CFArray, locations: stops.map { $0.0 })!
}

/// macOS 风格的连续曲率圆角矩形（超椭圆近似）
func squircle(_ r: CGRect) -> CGPath {
    let p = CGMutablePath()
    let n: CGFloat = 5, steps = 400
    let cx = r.midX, cy = r.midY, a = r.width / 2, b = r.height / 2
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = cx + a * (c >= 0 ? 1 : -1) * pow(abs(c), 2 / n)
        let y = cy + b * (s >= 0 ? 1 : -1) * pow(abs(s), 2 / n)
        if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
    }
    p.closeSubpath()
    return p
}

/// 透镜状全景长条：上下边缘向两端收拢（柱面投影后全景的外形）。坐标系 y 向下
func panoBand(x0: CGFloat, x1: CGFloat, top: CGFloat, bottom: CGFloat, bow: CGFloat, corner: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let mid = (x0 + x1) / 2, half = (x1 - x0) / 2
    func yTop(_ x: CGFloat) -> CGFloat { let t = (x - mid) / half; return top + bow * t * t }
    func yBot(_ x: CGFloat) -> CGFloat { let t = (x - mid) / half; return bottom - bow * t * t }
    let steps = 120
    p.move(to: CGPoint(x: x0 + corner, y: yTop(x0 + corner)))
    for i in 0...steps { let x = x0 + corner + (x1 - x0 - 2 * corner) * CGFloat(i) / CGFloat(steps); p.addLine(to: CGPoint(x: x, y: yTop(x))) }
    p.addQuadCurve(to: CGPoint(x: x1, y: yTop(x1) + corner), control: CGPoint(x: x1, y: yTop(x1)))
    p.addLine(to: CGPoint(x: x1, y: yBot(x1) - corner))
    p.addQuadCurve(to: CGPoint(x: x1 - corner, y: yBot(x1 - corner)), control: CGPoint(x: x1, y: yBot(x1)))
    for i in 0...steps { let x = x1 - corner - (x1 - x0 - 2 * corner) * CGFloat(i) / CGFloat(steps); p.addLine(to: CGPoint(x: x, y: yBot(x))) }
    p.addQuadCurve(to: CGPoint(x: x0, y: yBot(x0) - corner), control: CGPoint(x: x0, y: yBot(x0)))
    p.addLine(to: CGPoint(x: x0, y: yTop(x0) + corner))
    p.addQuadCurve(to: CGPoint(x: x0 + corner, y: yTop(x0 + corner)), control: CGPoint(x: x0, y: yTop(x0)))
    p.closeSubpath()
    return p
}

// 长条在底板中垂直居中（底板中心 y = 512）
let bandX0: CGFloat = 140, bandX1: CGFloat = 884, bandTop: CGFloat = 377, bandBottom: CGFloat = 647, bandBow: CGFloat = 34
let horizon: CGFloat = 537

/// 长条内的画面：天空、落日、远山、楼群、海面、倒影、接缝
func drawBandContent(_ ctx: CGContext, _ band: CGPath) {
    let x0 = bandX0, top = bandTop, bottom = bandBottom


    ctx.saveGState()
    ctx.addPath(band); ctx.clip()
    // 天空
    ctx.drawLinearGradient(gradient([(0, 0x2B3E8C, 1), (0.30, 0x6A5AA8, 1), (0.62, 0xD9809A, 1), (0.84, 0xF5A25F, 1), (1, 0xFFD38A, 1)]),
                           start: CGPoint(x: 512, y: top), end: CGPoint(x: 512, y: horizon), options: [])
    // 落日光晕
    let sun = CGPoint(x: 548, y: horizon - 4)
    ctx.drawRadialGradient(gradient([(0, 0xFFF4D6, 1), (0.10, 0xFFE2A0, 0.95), (0.35, 0xFFB46B, 0.45), (1, 0xFF9A5C, 0)]),
                           startCenter: sun, startRadius: 0, endCenter: sun, endRadius: 260, options: [])
    // 远山
    let hills = CGMutablePath()
    hills.move(to: CGPoint(x: x0, y: horizon))
    hills.addLine(to: CGPoint(x: x0, y: horizon - 22))
    hills.addCurve(to: CGPoint(x: 320, y: horizon - 14), control1: CGPoint(x: 210, y: horizon - 50), control2: CGPoint(x: 270, y: horizon - 40))
    hills.addCurve(to: CGPoint(x: 440, y: horizon - 3), control1: CGPoint(x: 360, y: horizon + 2), control2: CGPoint(x: 410, y: horizon - 12))
    hills.addLine(to: CGPoint(x: 440, y: horizon))
    hills.closeSubpath()
    ctx.addPath(hills); ctx.setFillColor(color(0x3A2F5E, 0.85)); ctx.fillPath()
    // 楼群剪影（右侧）
    let towers: [(CGFloat, CGFloat, CGFloat)] = [   // (x, 宽, 高)
        (690, 14, 40), (706, 20, 74), (728, 13, 52), (743, 24, 108), (769, 16, 66), (787, 11, 46),
        (800, 19, 86), (821, 13, 56), (836, 20, 40), (858, 16, 30),
    ]
    ctx.setFillColor(color(0x241C42))
    for (x, w, h) in towers {
        let r = CGRect(x: x, y: horizon - h, width: w, height: h)
        ctx.fill(r)
        // 尖顶
        if h > 80 {
            ctx.beginPath(); ctx.move(to: CGPoint(x: x, y: horizon - h)); ctx.addLine(to: CGPoint(x: x + w / 2, y: horizon - h - 14))
            ctx.addLine(to: CGPoint(x: x + w, y: horizon - h)); ctx.closePath(); ctx.fillPath()
        }
    }
    // 岸线
    ctx.fill(CGRect(x: 660, y: horizon - 6, width: 230, height: 6))
    // 海面
    ctx.drawLinearGradient(gradient([(0, 0x6B4F7E, 1), (0.25, 0x3C3A6B, 1), (1, 0x14193A, 1)]),
                           start: CGPoint(x: 512, y: horizon), end: CGPoint(x: 512, y: bottom), options: [])
    // 落日倒影：越往下越宽、越淡，宽窄与位置不规则
    var y = horizon + 7
    var k = 0
    let jitter: [CGFloat] = [0, -9, 6, -4, 11, -12, 3, 8, -6, 13, -10, 4, -2, 9]
    let widthF: [CGFloat] = [1.0, 0.55, 0.8, 0.45, 0.95, 0.6, 0.75, 0.5, 0.9, 0.4, 0.7, 0.55, 0.8, 0.5]
    while y < bottom - 4 {
        let d = y - horizon
        let spread = 26 + d * 0.9
        let alpha = max(0, 0.9 - d / 120)
        let w = spread * widthF[k % widthF.count]
        ctx.setFillColor(color(0xFFDDA6, alpha))
        let h: CGFloat = 3.5 + d * 0.02
        ctx.addPath(CGPath(roundedRect: CGRect(x: sun.x - w / 2 + jitter[k % jitter.count] * (1 + d / 60), y: y, width: w, height: h),
                           cornerWidth: h / 2, cornerHeight: h / 2, transform: nil))
        ctx.fillPath()
        y += 7 + d * 0.06; k += 1
    }
    // 细波纹
    for i in 0..<7 {
        let yy = horizon + 18 + CGFloat(i) * 14
        let xs: [CGFloat] = [190, 270, 360, 720, 790]
        for (j, xx) in xs.enumerated() where (i + j) % 2 == 0 {
            ctx.setFillColor(color(0xC9C2EE, 0.16))
            let w: CGFloat = 22 + CGFloat((i * 7 + j * 5) % 18)
            ctx.addPath(CGPath(roundedRect: CGRect(x: xx + CGFloat((i * 23 + j * 11) % 44), y: yy, width: w, height: 2.5),
                               cornerWidth: 1.25, cornerHeight: 1.25, transform: nil))
            ctx.fillPath()
        }
    }
    // 接缝：三张照片的拼接处，用缝线式的白色短划表示
    for sx: CGFloat in [388, 636] {
        var yy = top - 10
        while yy < bottom + 10 {
            ctx.setFillColor(color(0xFFFFFF, 0.75))
            ctx.addPath(CGPath(roundedRect: CGRect(x: sx - 2.5, y: yy, width: 5, height: 16), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            ctx.fillPath()
            yy += 28
        }
    }
    // 玻璃高光
    ctx.drawLinearGradient(gradient([(0, 0xFFFFFF, 0.22), (0.35, 0xFFFFFF, 0.04), (1, 0xFFFFFF, 0)]),
                           start: CGPoint(x: 512, y: top), end: CGPoint(x: 512, y: horizon), options: [])
    ctx.restoreGState()
}

/// 在 1024×1024 的设计坐标中绘制（y 向下）
func drawIcon(_ ctx: CGContext) {
    // 底板：Apple 图标网格，主体 824×824，四周各留 100
    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    // macOS 图标网格的连续圆角（半径约为边长的 22.4%）
    let platePath = CGPath(roundedRect: plate, cornerWidth: 185, cornerHeight: 185, transform: nil)
    // 投影
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * shadowScale), blur: 24 * shadowScale, color: color(0x000000, 0.35))
    ctx.addPath(platePath); ctx.setFillColor(color(0x101836)); ctx.fillPath()
    ctx.restoreGState()
    // 底板渐变
    ctx.saveGState()
    ctx.addPath(platePath); ctx.clip()
    ctx.drawLinearGradient(gradient([(0, 0x1C2A5E, 1), (0.55, 0x121B3D, 1), (1, 0x0A0F24, 1)]),
                           start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    // 顶部柔光
    ctx.drawRadialGradient(gradient([(0, 0x5B6FB8, 0.35), (1, 0x5B6FB8, 0)]),
                           startCenter: CGPoint(x: 512, y: 150), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 150), endRadius: 520, options: [])
    ctx.restoreGState()

    // 星点
    let stars: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [(232, 208, 3.2, 0.8), (318, 262, 2.2, 0.55), (452, 176, 2.6, 0.7), (604, 232, 2.0, 0.5),
                                                        (700, 168, 3.0, 0.75), (790, 250, 2.2, 0.55), (548, 290, 1.8, 0.4), (380, 196, 1.6, 0.4),
                                                        (300, 790, 1.8, 0.3), (728, 820, 2.0, 0.3)]
    for (x, y, r, a) in stars {
        ctx.setFillColor(color(0xE6E9FF, a)); ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }

    // 全景长条
    let band = panoBand(x0: bandX0, x1: bandX1, top: bandTop, bottom: bandBottom, bow: bandBow, corner: 20)
    // 长条阴影与本体
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14 * shadowScale), blur: 30 * shadowScale, color: color(0x000000, 0.55))
    ctx.addPath(band); ctx.setFillColor(color(0x000000)); ctx.fillPath()
    ctx.restoreGState()
    drawBandContent(ctx, band)
    // 长条描边
    ctx.addPath(band); ctx.setStrokeColor(color(0xFFFFFF, 0.55)); ctx.setLineWidth(3); ctx.strokePath()
}

func render(_ px: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    // 设计坐标 y 向下，CoreGraphics y 向上
    shadowScale = CGFloat(px) / 1024
    ctx.translateBy(x: 0, y: CGFloat(px)); ctx.scaleBy(x: CGFloat(px) / 1024, y: -CGFloat(px) / 1024)
    drawIcon(ctx)
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, _ url: URL) {
    let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
}

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns")
let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    writePNG(render(s), set.appendingPathComponent("icon_\(s)x\(s).png"))
    writePNG(render(s * 2), set.appendingPathComponent("icon_\(s)x\(s)@2x.png"))
}
writePNG(render(1024), out.deletingPathExtension().appendingPathExtension("png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out.path]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "已生成 \(out.path)" : "iconutil 失败")
