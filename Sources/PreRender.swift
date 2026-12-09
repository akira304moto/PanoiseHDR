import Foundation
import CoreGraphics
import simd

// MARK: - 渲染前的几何校正（旋转 + 地平线曲线）
//
// 在拼接点（相机姿态）求好之后、渲染之前，让用户在一张低分辨率草图上调旋转和地平线曲线；确定后，
// 这两项并入“画布坐标 → 全景投影坐标”的映射：先把画布绕中心旋转 angle，再按列竖直平移 curve（均在旋转后的画布里）。
// 光流、接缝、融合都从源照片一次性采样到校正后的画布，不再有“先渲染、再旋转重采样”的第二次重采样，
// 接缝也直接落在校正后的几何上。
struct PreXform {
    let c: Vec2                       // 旋转中心（全景像素）
    let ca: Double, sa: Double
    let xo: Double, w1: Double, h1: Double    // 旋转后外接框：左边界、宽、高（不含竖直余量）
    let yo: Double
    let lut: [Double]                 // 曲线表：等分 [0,1]，值为 画布高度 h1 的比例（正 = 内容下移）
    let lutFloat: [Float]
    let bounds: IRect                 // 校正后的画布范围（含竖直余量）
    static let lutN = 1025

    /// fullPad: 竖直余量固定按曲线上限留足（预览用，拖曲线时画面尺寸不变）；渲染时按曲线实际幅度留
    init(source b: IRect, angleDeg: Double, curve: HorizonCurve, fullPad: Bool = false) {
        let t = angleDeg * Double.pi / 180
        ca = cos(t); sa = sin(t)
        c = Vec2(Double(b.x0 + b.x1) / 2, Double(b.y0 + b.y1) / 2)
        let W = Double(b.w), H = Double(b.h)
        let rw = abs(W * ca) + abs(H * sa), rh = abs(W * sa) + abs(H * ca)
        xo = floor(c.x - rw / 2); w1 = ceil(c.x + rw / 2) - xo
        yo = floor(c.y - rh / 2); h1 = ceil(c.y + rh / 2) - yo
        var tab = [Double](repeating: 0, count: PreXform.lutN)
        if !curve.isIdentity {
            for k in 0..<PreXform.lutN { tab[k] = curve.value(Double(k) / Double(PreXform.lutN - 1)) }
        }
        lut = tab
        lutFloat = tab.map(Float.init)
        let m = tab.map { abs($0) }.max() ?? 0
        let pad = fullPad ? Int(ceil(HorizonCurve.limit * h1)) + 1 : (m < 1e-9 ? 0 : Int(ceil(m * h1)) + 1)
        bounds = IRect(x0: Int(xo), y0: Int(yo) - pad, x1: Int(xo + w1), y1: Int(yo + h1) + pad)
    }

    @inline(__always) func curveAt(_ fx: Double) -> Double {
        let t = min(max(fx, 0), 1) * Double(PreXform.lutN - 1)
        let i = min(Int(t), PreXform.lutN - 2)
        let f = t - Double(i)
        return lut[i] * (1 - f) + lut[i + 1] * f
    }

    /// 校正前的全景像素 → 校正后的画布坐标
    @inline(__always) func forward(_ p: Vec2) -> Vec2 {
        let dx = p.x - c.x, dy = p.y - c.y
        let qx = c.x + ca * dx - sa * dy, qy = c.y + sa * dx + ca * dy
        return Vec2(qx, qy + curveAt((qx - xo) / w1) * h1)
    }

    /// 校正后的画布坐标 → 校正前的全景像素（渲染时每个画布像素从这里取样）
    @inline(__always) func inverse(_ X: Double, _ Y: Double) -> Vec2 {
        let qy = Y - curveAt((X - xo) / w1) * h1
        let dx = X - c.x, dy = qy - c.y
        return Vec2(c.x + ca * dx + sa * dy, c.y - sa * dx + ca * dy)
    }

    /// 一个包围盒校正后的包围盒（沿周长取样，保守外扩 2 像素）
    func box(_ b: IRect) -> IRect {
        var x0 = Double.infinity, y0 = Double.infinity, x1 = -Double.infinity, y1 = -Double.infinity
        let n = 24
        for k in 0...n {
            let t = Double(k) / Double(n)
            let xs = Double(b.x0) + t * Double(b.w), ys = Double(b.y0) + t * Double(b.h)
            for p in [Vec2(xs, Double(b.y0)), Vec2(xs, Double(b.y1)), Vec2(Double(b.x0), ys), Vec2(Double(b.x1), ys)] {
                let q = forward(p)
                x0 = min(x0, q.x); y0 = min(y0, q.y); x1 = max(x1, q.x); y1 = max(y1, q.y)
            }
        }
        return IRect(x0: Int(floor(x0)) - 2, y0: Int(floor(y0)) - 2, x1: Int(ceil(x1)) + 2, y1: Int(ceil(y1)) + 2)
    }
}

/// 用户在草图上确定的校正
struct PreAdjust { var angle: Double; var curve: HorizonCurve }

/// 渲染前的低分辨率草图（未校正的全景，简单羽化，无曝光补偿与接缝优化）
struct PreDraft {
    let source: IRect                 // 未校正的画布范围（全景像素）
    let w: Int, h: Int
    let scale: Double                 // 草图像素 / 全景像素
    let buf: [UInt16]                 // RGBA16 预乘，编码域

    /// 渲染后默认会自动裁到不透明区域内最大的矩形：在草图上按同一个映射预估这个裁剪框，
    /// 返回占草图预览画布（fullPad）的比例（0…1）。校正页把框外压暗，看到的就是渲染后的构图
    func predictedCrop(angle: Double, curve: HorizonCurve, maxW: Int = 1200) -> CGRect? {
        let x = PreXform(source: source, angleDeg: angle, curve: curve, fullPad: true)
        let k = min(scale, Double(maxW) / Double(x.bounds.w))
        let ow = max(1, Int((Double(x.bounds.w) * k).rounded())), oh = max(1, Int((Double(x.bounds.h) * k).rounded()))
        let sx = Double(x.bounds.w) / Double(ow), sy = Double(x.bounds.h) / Double(oh)
        var mask = [UInt8](repeating: 0, count: ow * oh)
        let W = w, H = h
        mask.withUnsafeMutableBufferPointer { mp in
            let M = mp.baseAddress!
            buf.withUnsafeBufferPointer { ip in
                let I = ip.baseAddress!
                parallelFor(oh) { oy in
                    let Y = Double(x.bounds.y0) + (Double(oy) + 0.5) * sy
                    for ox in 0..<ow {
                        let p = x.inverse(Double(x.bounds.x0) + (Double(ox) + 0.5) * sx, Y)
                        // 双线性采样的四个邻点都有图像才算不透明（与渲染后的掩码一样偏保守）
                        let u = (p.x - Double(source.x0)) * scale - 0.5, v = (p.y - Double(source.y0)) * scale - 0.5
                        let ix = Int(floor(u)), iy = Int(floor(v))
                        guard ix >= 0, iy >= 0, ix + 1 < W, iy + 1 < H else { continue }
                        let a = I[(iy * W + ix) * 4 + 3], b = I[(iy * W + ix + 1) * 4 + 3]
                        let c = I[((iy + 1) * W + ix) * 4 + 3], d = I[((iy + 1) * W + ix + 1) * 4 + 3]
                        if min(min(a, b), min(c, d)) > 0 { M[oy * ow + ox] = 255 }
                    }
                }
            }
        }
        guard mask.contains(255) else { return nil }
        let r = StitchResult.computeAutoCrop(mask: mask, w: ow, h: oh)
        return CGRect(x: Double(r.x0) / Double(ow), y: Double(r.y0) / Double(oh),
                      width: Double(r.w) / Double(ow), height: Double(r.h) / Double(oh))
    }

    /// 按校正生成预览：与渲染时同一个映射，所见即所得
    func render(angle: Double, curve: HorizonCurve, maxW: Int = 4000) -> CGImage? { renderWithXform(angle: angle, curve: curve, maxW: maxW)?.0 }
    func renderWithXform(angle: Double, curve: HorizonCurve, maxW: Int = 4000) -> (CGImage, PreXform)? {
        let x = PreXform(source: source, angleDeg: angle, curve: curve, fullPad: true)
        let k = min(scale, Double(maxW) / Double(x.bounds.w))   // 输出不超过屏幕上实际占的像素，拖动时重采样更快
        let ow = max(1, Int((Double(x.bounds.w) * k).rounded())), oh = max(1, Int((Double(x.bounds.h) * k).rounded()))
        let sx = Double(x.bounds.w) / Double(ow), sy = Double(x.bounds.h) / Double(oh)
        var out = [UInt16](repeating: 0, count: ow * oh * 4)
        let W = w, H = h
        out.withUnsafeMutableBufferPointer { op in
            let O = op.baseAddress!
            buf.withUnsafeBufferPointer { ip in
                let I = ip.baseAddress!
                parallelFor(oh) { oy in
                    let Y = Double(x.bounds.y0) + (Double(oy) + 0.5) * sy
                    for ox in 0..<ow {
                        let X = Double(x.bounds.x0) + (Double(ox) + 0.5) * sx
                        let p = x.inverse(X, Y)
                        let u = (p.x - Double(source.x0)) * scale - 0.5, v = (p.y - Double(source.y0)) * scale - 0.5
                        let ix = Int(floor(u)), iy = Int(floor(v))
                        let fx = Float(u - Double(ix)), fy = Float(v - Double(iy))
                        var acc = SIMD4<Float>(repeating: 0)
                        for (dy, wy) in [(0, 1 - fy), (1, fy)] {
                            let yy = iy + dy
                            if yy < 0 || yy >= H { continue }
                            for (dx, wx) in [(0, 1 - fx), (1, fx)] {
                                let xx = ix + dx
                                if xx < 0 || xx >= W { continue }
                                let k = (yy * W + xx) * 4
                                acc += SIMD4(Float(I[k]), Float(I[k + 1]), Float(I[k + 2]), Float(I[k + 3])) * (wx * wy)
                            }
                        }
                        let o = (oy * ow + ox) * 4
                        for c in 0..<4 { O[o + c] = UInt16(min(max(acc[c], 0), 65535)) }
                    }
                }
            }
        }
        guard let img = makeImage16(out, w: ow, h: oh, colorSpace: displayP3, alpha: true) else { return nil }
        return (img, x)
    }
}
