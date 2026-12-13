import Foundation
import simd
import Accelerate

// MARK: - 视差的局部对齐（光流）

/// 某张图在画布上的位移场（单位：画布像素）。输出画布 (X, Y) 处改为从该图的 (X + dx, Y + dy) 取样。
/// 网格与画布对齐：网格点 (gx, gy) 对应画布坐标 (canvasX0 + (x0 + gx) * step, canvasY0 + (y0 + gy) * step)
struct DisplacementField {
    let canvasX0: Int, canvasY0: Int
    let x0: Int, y0: Int, w: Int, h: Int, step: Int
    var dx: [Float], dy: [Float]

    /// 双线性插值；网格外为 0
    @inline(__always) func at(_ X: Double, _ Y: Double) -> (Float, Float) {
        let fx = Float((X - Double(canvasX0)) / Double(step)) - Float(x0)
        let fy = Float((Y - Double(canvasY0)) / Double(step)) - Float(y0)
        if fx < 0 || fy < 0 || fx > Float(w - 1) || fy > Float(h - 1) { return (0, 0) }
        let ix = min(Int(fx), w - 2), iy = min(Int(fy), h - 2)
        if ix < 0 || iy < 0 { return (0, 0) }
        let tx = fx - Float(ix), ty = fy - Float(iy)
        let i = iy * w + ix
        @inline(__always) func lerp(_ a: [Float]) -> Float {
            (a[i] * (1 - tx) + a[i + 1] * tx) * (1 - ty) + (a[i + w] * (1 - tx) + a[i + w + 1] * tx) * ty
        }
        return (lerp(dx), lerp(dy))
    }
}

/// 计算各图的位移场。
///
/// 手持边走边拍时相机有明显平移，远近不同的楼之间存在视差：只用旋转对齐，一栋楼对齐了，前后的楼就错开，
/// 接缝从楼上穿过时会把楼“吞掉”一截或拼出错乱的纹理。这里对每对相邻图像的重叠区计算稠密光流
/// （金字塔 Lucas–Kanade），两张图各向对方移动一半，在中间汇合；位移在重叠区中央为全量，
/// 向重叠区边缘平滑减到 0，图像其余部分不受影响。
/// - step: 网格步长（画布像素）
/// - lumaAt: (图像, 画布 X, 画布 Y) -> 曝光统一后的亮度（编码域），无效返回 nil
func computeDisplacementFields(maps: [WarpMap], boxes: [IRect], canvas: IRect, step: Int,
                               progress: ((Double) -> Void)? = nil,
                               lumaAt: (Int, Double, Double) -> Float?) -> [DisplacementField?] {
    let n = maps.count
    let G = step
    // 各图在网格坐标中的范围
    func gridRect(_ b: IRect) -> IRect {
        IRect(x0: max(0, (b.x0 - canvas.x0) / G), y0: max(0, (b.y0 - canvas.y0) / G),
              x1: min((canvas.w + G - 1) / G + 1, (b.x1 - canvas.x0 + G - 1) / G + 1),
              y1: min((canvas.h + G - 1) / G + 1, (b.y1 - canvas.y0 + G - 1) / G + 1))
    }
    var fields: [DisplacementField?] = (0..<n).map { i in
        let r = gridRect(boxes[i])
        guard !r.isEmpty else { return nil }
        return DisplacementField(canvasX0: canvas.x0, canvasY0: canvas.y0, x0: r.x0, y0: r.y0, w: r.w, h: r.h, step: G,
                                 dx: [Float](repeating: 0, count: r.w * r.h), dy: [Float](repeating: 0, count: r.w * r.h))
    }
    var pairs: [(Int, Int, IRect)] = []
    for i in 0..<n { for j in (i + 1)..<n {
        let r = gridRect(boxes[i]).intersect(gridRect(boxes[j]))
        if r.w >= 16 && r.h >= 16 { pairs.append((i, j, r)) }
    } }
    // 各对的结果先各自存好，并行结束后按配对顺序累加：并行累加的先后随线程调度变化，浮点和会有微小差异，
    // 进而改变接缝走向，同样的输入每次输出不同
    var results = [(u: [Float], v: [Float], taper: [Float])?](repeating: nil, count: pairs.count)
    let lock = NSLock()
    var donePairs = 0
    parallelFor(pairs.count) { pi in
        // 每对图结束（含提前放弃）时汇报：已完成的对数 / 总对数
        defer { lock.lock(); donePairs += 1; let f = Double(donePairs) / Double(pairs.count); lock.unlock(); progress?(f) }
        let (i, j, r) = pairs[pi]
        let w = r.w, h = r.h, N = w * h
        // 可能构成“第三张图”的只有包围盒与本对重叠区相交的图（外扩 64 像素保险）；其余图在这里必然无效，不必逐点投影
        let pr = IRect(x0: canvas.x0 + r.x0 * G - 64, y0: canvas.y0 + r.y0 * G - 64, x1: canvas.x0 + r.x1 * G + 64, y1: canvas.y0 + r.y1 * G + 64)
        let thirds = (0..<n).filter { $0 != i && $0 != j && !boxes[$0].intersect(pr).isEmpty }
        var I0 = [Float](repeating: 0, count: N), I1 = I0, V0 = I0, V1 = I0
        var taper = [Float](repeating: 0, count: N)
        var rowBoth = [Int](repeating: 0, count: h)
        // 逐行并行采样（各点互不相关）
        I0.withUnsafeMutableBufferPointer { i0p in I1.withUnsafeMutableBufferPointer { i1p in
        V0.withUnsafeMutableBufferPointer { v0p in V1.withUnsafeMutableBufferPointer { v1p in
        taper.withUnsafeMutableBufferPointer { tp in rowBoth.withUnsafeMutableBufferPointer { bp in
        let I0 = i0p.baseAddress!, I1 = i1p.baseAddress!, V0 = v0p.baseAddress!, V1 = v1p.baseAddress!
        let taper = tp.baseAddress!, RB = bp.baseAddress!
        parallelFor(h) { y in
            let Y = Double(canvas.y0 + (r.y0 + y) * G)
            for x in 0..<w {
                let X = Double(canvas.x0 + (r.x0 + x) * G)
                let k = y * w + x
                if let a = lumaAt(i, X, Y) { I0[k] = a; V0[k] = 1 }
                if let b = lumaAt(j, X, Y) { I1[k] = b; V1[k] = 1 }
                if V0[k] > 0 && V1[k] > 0, let p = maps[i].map(X, Y), let q = maps[j].map(X, Y) {
                    // 重叠区中央为 1、边缘为 0
                    let a = maps[i].weight(p), b = maps[j].weight(q)
                    let s = a + b
                    taper[k] = s > 0 ? Float(4 * a * b / (s * s)) : 0
                    // 三张图重叠处只由权重最高的两张（接缝真正所在的一对）对齐，否则位移会重复累加。
                    // 第三张图的权重升到 min(a, b) 时平滑减到 0；硬切会让位移场在图内突变，把画面撕出一道直缝
                    let lo = min(a, b)
                    var third = 0.0
                    for o in thirds {
                        if let r = maps[o].map(X, Y) { third = max(third, maps[o].weight(r)) }
                    }
                    if third > 0 { taper[k] *= Float(lo > 0 ? max(0, 1 - third / lo) : 0) }
                    RB[y] += 1
                }
            }
        }
        } } } } } }
        let both = rowBoth.reduce(0, +)
        if both < 256 { return }
        // 整个重叠区都被第三张图占据（这对图之间没有真正的接缝）时位移权重处处为 0，结果不会产生任何作用，省去光流
        if !taper.contains(where: { $0 > 0 }) { return }
        guard let (u, v) = robustFlow(I0, V0, I1, V1, w: w, h: h) else { return }
        // 验证：在有纹理处比较对齐前后两图的差异。视差确实存在时（楼宇）差异明显下降；
        // 水波、重复纹理上的光流往往是错配，对齐后并不更吻合，此时整对放弃，宁可不动
        var e0: Float = 0, e1: Float = 0
        for y in 1..<(h - 1) { for x in 1..<(w - 1) {
            let k = y * w + x
            guard V0[k] > 0, V1[k] > 0, V0[k - 1] > 0, V0[k + 1] > 0, V0[k - w] > 0, V0[k + w] > 0 else { continue }
            let gx = I0[k + 1] - I0[k - 1], gy = I0[k + w] - I0[k - w]
            let g2 = gx * gx + gy * gy
            if g2 < 4e-4 { continue }
            e0 += abs(I1[k] - I0[k])
            e1 += abs(bilinear(I1, w, h, Float(x) + u[k], Float(y) + v[k]) - I0[k])
        } }
        if !(e1 < 0.85 * e0) { return }
        lock.lock(); results[pi] = (u, v, taper); lock.unlock()
    }
    for (pi, res) in results.enumerated() {
        guard let (u, v, taper) = res else { continue }
        let (i, j, r) = pairs[pi]
        let w = r.w, h = r.h
        // 两图各移动一半：输出处 i 取样于 x − F/2，j 取样于 x + F/2
        for (img, sign) in [(i, Float(-0.5)), (j, Float(0.5))] {
            guard var f = fields[img] else { continue }
            for y in 0..<h {
                let fy = r.y0 + y - f.y0
                guard fy >= 0 && fy < f.h else { continue }
                for x in 0..<w {
                    let fx = r.x0 + x - f.x0
                    guard fx >= 0 && fx < f.w else { continue }
                    let k = y * w + x, t = taper[k] * sign * Float(G)
                    if t == 0 { continue }
                    f.dx[fy * f.w + fx] += t * u[k]
                    f.dy[fy * f.w + fx] += t * v[k]
                }
            }
            fields[img] = f
        }
    }
    return fields
}

/// 稠密光流（金字塔 Lucas–Kanade）：返回 (u, v, 结构张量最小特征值)，使 I1(x + u, y + v) ≈ I0(x, y)，单位为网格像素
private func rawFlow(_ I0: [Float], _ V0: [Float], _ I1: [Float], _ V1: [Float], w: Int, h: Int) -> ([Float], [Float], [Float]) {
    if let g = GPUExtra.shared, let r = g.rawFlow(I0, V0, I1, V1, w: w, h: h) { return r }
    // 金字塔
    var levels: [(w: Int, h: Int, i0: [Float], v0: [Float], i1: [Float], v1: [Float])] = [(w, h, I0, V0, I1, V1)]
    while levels.count < 6 {
        let p = levels.last!
        if min(p.w, p.h) < 48 { break }
        let w2 = p.w / 2, h2 = p.h / 2
        func down(_ a: [Float], _ m: [Float]) -> ([Float], [Float]) {
            var o = [Float](repeating: 0, count: w2 * h2), om = o
            o.withUnsafeMutableBufferPointer { op in om.withUnsafeMutableBufferPointer { mp in
                let O = op.baseAddress!, OM = mp.baseAddress!
                parallelFor(h2) { y in
                    for x in 0..<w2 {
                        var s: Float = 0, c: Float = 0
                        for dy in 0..<2 { for dx in 0..<2 {
                            let k = (2 * y + dy) * p.w + 2 * x + dx
                            s += a[k] * m[k]; c += m[k]
                        } }
                        if c > 0 { O[y * w2 + x] = s / c; OM[y * w2 + x] = c >= 3 ? 1 : 0 }
                    }
                }
            } }
            return (o, om)
        }
        let (a, am) = down(p.i0, p.v0), (b, bm) = down(p.i1, p.v1)
        levels.append((w2, h2, a, am, b, bm))
    }

    var u = [Float](repeating: 0, count: levels.last!.w * levels.last!.h), v = u
    var conf: [Float] = []
    for li in stride(from: levels.count - 1, through: 0, by: -1) {
        let L = levels[li], lw = L.w, lh = L.h, N = lw * lh
        if li < levels.count - 1 {
            // 上采样上一层的光流
            let pw = levels[li + 1].w, ph = levels[li + 1].h
            var nu = [Float](repeating: 0, count: N), nv = nu
            let ou = u, ov = v
            nu.withUnsafeMutableBufferPointer { up in nv.withUnsafeMutableBufferPointer { vp in
                let NU = up.baseAddress!, NV = vp.baseAddress!
                parallelFor(lh) { y in
                    for x in 0..<lw {
                        let sx = min(Float(x) / 2, Float(pw - 1)), sy = min(Float(y) / 2, Float(ph - 1))
                        NU[y * lw + x] = 2 * bilinear(ou, pw, ph, sx, sy)
                        NV[y * lw + x] = 2 * bilinear(ov, pw, ph, sx, sy)
                    }
                }
            } }
            u = nu; v = nv
        }
        // 梯度
        var Ix = [Float](repeating: 0, count: N), Iy = Ix
        Ix.withUnsafeMutableBufferPointer { xp in Iy.withUnsafeMutableBufferPointer { yp in
            let GX = xp.baseAddress!, GY = yp.baseAddress!
            parallelFor(max(lh - 2, 0)) { yy in
                let y = yy + 1
                for x in 1..<max(lw - 1, 1) {
                    let k = y * lw + x
                    GX[k] = (L.i0[k + 1] - L.i0[k - 1]) * 0.5
                    GY[k] = (L.i0[k + lw] - L.i0[k - lw]) * 0.5
                }
            }
        } }
        let rad = 8
        var minEig = [Float](repeating: 0, count: N)
        // 5 个量（a11 a12 a22 b1 b2）放在连续的 5 个平面里，整层复用缓冲；一次并行完成 5 个盒式求和
        var dat = [Float](repeating: 0, count: 5 * N), tmp = dat, box = dat
        for it in 0..<5 {
            dat.withUnsafeMutableBufferPointer { dp in
                let D = dp.baseAddress!
                D.update(repeating: 0, count: 5 * N)
                let A11 = D, A12 = D + N, A22 = D + 2 * N, B1 = D + 3 * N, B2 = D + 4 * N
                parallelFor(lh) { y in
                    for x in 0..<lw {
                        let k = y * lw + x
                        guard L.v0[k] > 0 else { continue }
                        let sx = Float(x) + u[k], sy = Float(y) + v[k]
                        guard sx >= 0, sy >= 0, sx <= Float(lw - 1), sy <= Float(lh - 1),
                              bilinear(L.v1, lw, lh, sx, sy) > 0.99 else { continue }
                        let it_ = bilinear(L.i1, lw, lh, sx, sy) - L.i0[k]
                        let gx = Ix[k], gy = Iy[k]
                        A11[k] = gx * gx; A12[k] = gx * gy; A22[k] = gy * gy
                        B1[k] = gx * it_; B2[k] = gy * it_
                    }
                }
            }
            dat.withUnsafeBufferPointer { dp in tmp.withUnsafeMutableBufferPointer { tp in box.withUnsafeMutableBufferPointer { bp in
                boxSumPlanes(dp.baseAddress!, tmp: tp.baseAddress!, into: bp.baseAddress!, lw, lh, rad, planes: 5)
            } } }
            let lambda: Float = 2e-4
            u.withUnsafeMutableBufferPointer { up in v.withUnsafeMutableBufferPointer { vp in
            minEig.withUnsafeMutableBufferPointer { ep in box.withUnsafeBufferPointer { bp in
                let U = up.baseAddress!, V = vp.baseAddress!, E = ep.baseAddress!
                let a11 = bp.baseAddress!, a12 = a11 + N, a22 = a11 + 2 * N, b1 = a11 + 3 * N, b2 = a11 + 4 * N
                parallelFor(lh) { y in
                    for k in (y * lw)..<((y + 1) * lw) {
                        let A = a11[k] + lambda, B = a12[k], D = a22[k] + lambda
                        let det = A * D - B * B
                        if det <= 1e-12 { continue }
                        let du = -(D * b1[k] - B * b2[k]) / det
                        let dv = -(-B * b1[k] + A * b2[k]) / det
                        U[k] += max(-2, min(2, du)); V[k] += max(-2, min(2, dv))
                        if it == 4 {
                            let tr = (a11[k] + a22[k]) * 0.5, dd = (a11[k] - a22[k]) * 0.5
                            E[k] = tr - sqrtf(dd * dd + a12[k] * a12[k])
                        }
                    }
                }
            } } } }
            // 去掉孤立的错误值（每层最后一次迭代后做一次即可）
            if it == 4 { u = median3(u, lw, lh); v = median3(v, lw, lh) }
        }
        if li == 0 { conf = minEig }
    }

    return (u, v, conf)
}

/// 可靠的光流：正反两个方向各算一次，只保留往返一致、纹理足够、位移后两图吻合的位置，
/// 再用归一化卷积平滑并外推到无纹理处（天空、平静水面）。
/// 海浪等在两次拍摄间移动的内容会被 LK 随机“匹配”上，但正反两个方向几乎不可能一致
/// fine = true：接缝窄带内的精细对齐。不限定水平方向、不做竖直平滑，平滑尺度更小，位移上限更低
func robustFlow(_ I0: [Float], _ V0: [Float], _ I1: [Float], _ V1: [Float], w: Int, h: Int, fine: Bool = false) -> ([Float], [Float])? {
    var fwd: ([Float], [Float], [Float]) = ([], [], []), bwd = fwd
    DispatchQueue.concurrentPerform(iterations: 2) { d in
        if d == 0 { fwd = rawFlow(I0, V0, I1, V1, w: w, h: h) } else { bwd = rawFlow(I1, V1, I0, V0, w: w, h: h) }
    }
    let (u, v, conf) = fwd, (ub, vb, _) = bwd
    // 置信度：结构张量最小特征值（窗口内纹理是否足以确定二维位移）× 位移后两图是否真的吻合
    let N = w * h
    let window = Float((2 * 8 + 1) * (2 * 8 + 1))
    var resid = [Float](repeating: 0, count: N)
    for y in 0..<h { for x in 0..<w {
        let k = y * w + x
        let sx = Float(x) + u[k], sy = Float(y) + v[k]
        resid[k] = abs(bilinear(I1, w, h, sx, sy) - I0[k])
    } }
    resid = gaussianBlur(resid, w: w, h: h, sigma: 2)
    var c = [Float](repeating: 0, count: N)
    var any = false
    for k in 0..<N where V0[k] > 0 && V1[k] > 0 {
        let e = conf[k] / window
        let fit = 1 / (1 + (resid[k] / 0.02) * (resid[k] / 0.02))
        let x = k % w, y = k / w
        let bx = bilinear(ub, w, h, Float(x) + u[k], Float(y) + v[k]), by = bilinear(vb, w, h, Float(x) + u[k], Float(y) + v[k])
        let fb = (u[k] + bx) * (u[k] + bx) + (v[k] + by) * (v[k] + by)
        let consistent = 1 / (1 + fb / 0.5)
        // 纹理阈值：天空的平滑渐变加上 JPEG 噪声也有微弱的二维梯度，LK 会把两图的亮度差“解释”成位移，必须排除
        let tex = max(0, e - 1e-4)
        c[k] = tex / (tex + 3e-4) * fit * consistent
        if c[k] > 0.3 { any = true }
    }
    if !any { return nil }

    // 视差来自平移，各深度的位移都沿同一方向（对极方向，侧向平移时为水平）。
    // 用可靠位置的光流估计这个方向，之后只保留沿它的分量：水面上的旋涡状误差被去掉，
    // 与该方向平行的结构（栏杆、海平面、楼层线）不会被扭弯。整体位移很小（没有视差）时不做局部对齐
    var sxx: Float = 0, sw: Float = 0
    for k in 0..<N where c[k] > 0.3 {
        sxx += c[k] * u[k] * u[k]; sw += c[k]
    }
    if sw < 50 { return nil }
    if !fine && sxx / sw < 0.25 { return nil }   // 水平方向均方根位移不到 0.5 个网格像素
    let twoD = fine
    // 归一化卷积：小尺度保留各楼自己的位移，大尺度把结果外推到无纹理处
    var cu = [Float](repeating: 0, count: N), cv = cu
    for k in 0..<N { cu[k] = c[k] * u[k]; cv[k] = c[k] * v[k] }
    func smooth(_ sigma: Float) -> ([Float], [Float], [Float]) {
        if sigma <= 6 {
            return (gaussianBlur(cu, w: w, h: h, sigma: sigma), gaussianBlur(cv, w: w, h: h, sigma: sigma), gaussianBlur(c, w: w, h: h, sigma: sigma))
        }
        // 大尺度：在 1/4 网格上模糊再插值回来，结果几乎相同而快得多
        let f = 4, w4 = (w + f - 1) / f, h4 = (h + f - 1) / f
        func pool(_ a: [Float]) -> [Float] {
            var o = [Float](repeating: 0, count: w4 * h4)
            for y in 0..<h { for x in 0..<w { o[(y / f) * w4 + x / f] += a[y * w + x] } }
            return o
        }
        func up(_ a: [Float]) -> [Float] {
            var o = [Float](repeating: 0, count: N)
            for y in 0..<h { for x in 0..<w {
                o[y * w + x] = bilinear(a, w4, h4, (Float(x) + 0.5) / Float(f) - 0.5, (Float(y) + 0.5) / Float(f) - 0.5)
            } }
            return o
        }
        let sg = sigma / Float(f)
        return (up(gaussianBlur(pool(cu), w: w4, h: h4, sigma: sg)), up(gaussianBlur(pool(cv), w: w4, h: h4, sigma: sg)),
                up(gaussianBlur(pool(c), w: w4, h: h4, sigma: sg)))
    }
    let (su1, sv1, sc1) = smooth(fine ? 2 : 4), (su2, sv2, sc2) = smooth(fine ? 6 : 24)
    var al = [Float](repeating: 0, count: N), alV = al
    for k in 0..<N {
        let fu2 = sc2[k] > 1e-6 ? su2[k] / sc2[k] : 0, fv2 = sc2[k] > 1e-6 ? sv2[k] / sc2[k] : 0
        let fu1 = sc1[k] > 1e-6 ? su1[k] / sc1[k] : fu2, fv1 = sc1[k] > 1e-6 ? sv1[k] / sc1[k] : fv2
        let a = min(1, sc1[k] / 0.3)
        al[k] = a * fu1 + (1 - a) * fu2
        if twoD { alV[k] = a * fv1 + (1 - a) * fv2 }
    }
    if twoD {
        var ou = al, ov = alV
        let lim: Float = min(16, Float(min(w, h)) * 0.1)
        for k in 0..<N {
            let m = (ou[k] * ou[k] + ov[k] * ov[k]).squareRoot()
            if m > lim { ou[k] *= lim / m; ov[k] *= lim / m }
        }
        return (ou, ov)
    }
    // 位移沿竖直方向只能缓慢变化：同一列上下不同的位移会把竖直的柱子、楼边扭弯（近处栏杆前后是远处海面时尤甚）。
    // 左右相邻的楼位移不同（视差的主要形式）不受影响
    // sigma 12 时前景树旁的位移会沿楼边上下漂移，把楼边、窗列扭成 S 形（慈云山、expo 的幕布）；
    // 40 仍留有倾斜 / 弯曲，300 才够直。但无限制的大 sigma 会把远处的塔与下方很远的前景楼混在一起，把慈云山最高的塔扭弯，
    // 所以窗口半径限制在 500 行（250 时楼仍略有倾斜，650 起塔又弯；逐边跟踪量化：500 时楼的整体倾斜最接近 0，塔的漂移与 σ12 相同）；试过双边（位移相近才平均）反而让楼边又弯回去
    al = verticalBlur(al, w: w, h: h, sigma: 300)
    var ou = [Float](repeating: 0, count: N), ov = ou
    for k in 0..<N {
        ou[k] = al[k]
        ov[k] = 0
        // 超出合理范围的视为失败（全局对齐后的残余视差不会太大）
        let m = abs(ou[k]), lim = min(40, Float(min(w, h)) * 0.1)
        if m > lim { ou[k] *= lim / m }
    }
    return (ou, ov)
}

// MARK: - 接缝窄带内的精细对齐

/// 整幅重叠区的光流只允许水平位移，且为了不扭弯楼和栏杆会被强烈平滑，近处的路、护栏、电线这类
/// 与背景深度差很大的细长结构，在两张图里相差几个像素（还可能一张平、一张翘），接缝切过去就留下错台。
/// 这里在第一次算出接缝之后，只在接缝两侧的窄带里再做一次二维、小尺度的光流，把两图在接缝处对齐；
/// 位移从接缝处的全量向带边缘平滑减到 0，带外的画面不受影响。调用方随后应当重新计算接缝。
/// - step: 位移场网格步长（与 `computeDisplacementFields` 相同）
/// - band: 窄带半宽（画布像素）
func refineFieldsAtSeams(maps: [WarpMap], canvas: IRect, proj: Projection, scale s: Double,
                         grays: [Gray16], gains: [[Float]], fields: inout [DisplacementField?],
                         seams: SeamLabels, step G: Int, band: Int = 150, pre: PreXform? = nil,
                         progress: ((Double) -> Void)? = nil) {
    let w2 = seams.w, h2 = seams.h, L = seams.labels
    struct Acc { var x0 = Int.max, y0 = Int.max, x1 = Int.min, y1 = Int.min; var pts: [(Int, Int)] = [] }
    var acc = [Int: Acc]()
    func add(_ a: UInt16, _ b: UInt16, _ hx: Int, _ hy: Int) {
        guard a != SeamLabels.empty, b != SeamLabels.empty, a != b else { return }
        let key = (Int(min(a, b)) << 16) | Int(max(a, b))
        var v = acc[key] ?? Acc()
        v.x0 = min(v.x0, hx); v.x1 = max(v.x1, hx); v.y0 = min(v.y0, hy); v.y1 = max(v.y1, hy)
        v.pts.append((hx, hy))
        acc[key] = v
    }
    for hy in 0..<h2 {
        for hx in 0..<w2 {
            let a = L[hy * w2 + hx]
            if hx + 1 < w2 { add(a, L[hy * w2 + hx + 1], hx, hy) }
            if hy + 1 < h2 { add(a, L[(hy + 1) * w2 + hx], hx, hy) }
        }
    }

    let base = fields
    // 曝光统一、已有位移之后的亮度（编码域）；无效返回 nil
    func luma(_ i: Int, _ X: Double, _ Y: Double) -> Float? {
        var sx = X, sy = Y
        if let sf = base[i] {
            let (dx, dy) = sf.at(X, Y)
            sx += Double(dx); sy += Double(dy)
        }
        let q = pre?.inverse(sx, sy) ?? Vec2(sx, sy)
        let d = proj.inverse(q.x / s, q.y / s)
        guard let p = maps[i].project(d), p.x >= 2, p.y >= 2,
              p.x <= Double(grays[i].w - 3), p.y <= Double(grays[i].h - 3) else { return nil }
        var v = grays[i].px.withUnsafeBufferPointer { sampleBilinear16($0.baseAddress!, grays[i].w, grays[i].h, p.x, p.y) }
        if !gains[i].isEmpty {
            let g = logGainAt(gains[i], u: Float(p.x / Double(grays[i].w - 1)), v: Float(p.y / Double(grays[i].h - 1)))
            v = tfEncode(tfDecode(v) * expf(g.y))
        }
        return v
    }

    typealias RefineItem = (i: Int, j: Int, gx0: Int, gy0: Int, w: Int, h: Int, u: [Float], v: [Float], taper: [Float])
    let keys = acc.keys.sorted()
    var pairResults = [RefineItem?](repeating: nil, count: keys.count)
    let pLock = NSLock()
    var donePairs = 0
    parallelFor(keys.count) { pi in
        defer {
            pLock.lock(); donePairs += 1; let f = Double(donePairs) / Double(keys.count); pLock.unlock()
            progress?(f)
        }
        let key = keys[pi]
        let a = acc[key]!
        guard a.pts.count >= 16 else { return }
        let i = key >> 16, j = key & 0xFFFF
        guard let fi = base[i], let fj = base[j] else { return }
        // 窄带在位移场网格中的范围（网格与画布对齐：画布坐标 = canvas.x0 + 网格下标 × G）
        let gx0 = max(max(fi.x0, fj.x0), max(0, (2 * a.x0 - band) / G))
        let gy0 = max(max(fi.y0, fj.y0), max(0, (2 * a.y0 - band) / G))
        let gx1 = min(min(fi.x0 + fi.w, fj.x0 + fj.w), (2 * a.x1 + band) / G + 1)
        let gy1 = min(min(fi.y0 + fi.h, fj.y0 + fj.h), (2 * a.y1 + band) / G + 1)
        let w = gx1 - gx0, h = gy1 - gy0
        guard w >= 16, h >= 16 else { return }
        let N = w * h

        // 到接缝的距离（倒角变换，单位：网格像素）
        var dist = [Float](repeating: 1e6, count: N)
        for (hx, hy) in a.pts {
            let x = (2 * hx) / G - gx0, y = (2 * hy) / G - gy0
            if x >= 0 && x < w && y >= 0 && y < h { dist[y * w + x] = 0 }
        }
        let d1: Float = 1, d2: Float = 1.4142
        for y in 0..<h { for x in 0..<w {
            let k = y * w + x
            var v = dist[k]
            if x > 0 { v = min(v, dist[k - 1] + d1) }
            if y > 0 { v = min(v, dist[k - w] + d1) }
            if x > 0 && y > 0 { v = min(v, dist[k - w - 1] + d2) }
            if x + 1 < w && y > 0 { v = min(v, dist[k - w + 1] + d2) }
            dist[k] = v
        } }
        for y in stride(from: h - 1, through: 0, by: -1) { for x in stride(from: w - 1, through: 0, by: -1) {
            let k = y * w + x
            var v = dist[k]
            if x + 1 < w { v = min(v, dist[k + 1] + d1) }
            if y + 1 < h { v = min(v, dist[k + w] + d1) }
            if x + 1 < w && y + 1 < h { v = min(v, dist[k + w + 1] + d2) }
            if x > 0 && y + 1 < h { v = min(v, dist[k + w - 1] + d2) }
            dist[k] = v
        } }

        var I0 = [Float](repeating: 0, count: N), I1 = I0, V0 = I0, V1 = I0, taper = I0
        let bandG = Float(band) / Float(G)
        I0.withUnsafeMutableBufferPointer { i0p in I1.withUnsafeMutableBufferPointer { i1p in
        V0.withUnsafeMutableBufferPointer { v0p in V1.withUnsafeMutableBufferPointer { v1p in
        taper.withUnsafeMutableBufferPointer { tp in
            let P0 = i0p.baseAddress!, P1 = i1p.baseAddress!, Q0 = v0p.baseAddress!, Q1 = v1p.baseAddress!, T = tp.baseAddress!
            parallelFor(h) { y in
                let Y = Double(canvas.y0 + (gy0 + y) * G)
                for x in 0..<w {
                    let k = y * w + x
                    let t = dist[k] / bandG
                    guard t < 1 else { continue }
                    let X = Double(canvas.x0 + (gx0 + x) * G)
                    if let p = luma(i, X, Y) { P0[k] = p; Q0[k] = 1 }
                    if let q = luma(j, X, Y) { P1[k] = q; Q1[k] = 1 }
                    if Q0[k] > 0 && Q1[k] > 0 { T[k] = 0.5 * (1 + cosf(Float.pi * t)) }
                }
            }
        } } } } }
        guard taper.filter({ $0 > 0.5 }).count >= 256 else { return }
        // 窄带之外不参与光流
        for k in 0..<N where taper[k] == 0 { V0[k] = 0; V1[k] = 0 }
        guard let (u, v) = robustFlow(I0, V0, I1, V1, w: w, h: h, fine: true) else { return }

        // 验证：靠近接缝、有纹理处，对齐后两图的差异必须明显下降，否则放弃（水波、重复纹理上的光流多为错配）
        var e0: Float = 0, e1: Float = 0
        for y in 1..<(h - 1) { for x in 1..<(w - 1) {
            let k = y * w + x
            guard taper[k] > 0.5, V0[k - 1] > 0, V0[k + 1] > 0, V0[k - w] > 0, V0[k + w] > 0 else { continue }
            let gx = I0[k + 1] - I0[k - 1], gy = I0[k + w] - I0[k - w]
            if gx * gx + gy * gy < 4e-4 { continue }
            e0 += abs(I1[k] - I0[k])
            let sx = min(max(Float(x) + u[k], 0), Float(w - 1)), sy = min(max(Float(y) + v[k], 0), Float(h - 1))
            e1 += abs(bilinear(I1, w, h, sx, sy) - I0[k])
        } }
        if !(e0 > 0 && e1 < 0.8 * e0) { return }
        let conf = flowConfidence(I0, V0, I1, V1, u: u, v: v, w: w, h: h)
        for k in 0..<N { taper[k] *= conf[k] }
        guard taper.contains(where: { $0 > 0.05 }) else { return }
        pairResults[pi] = (i, j, gx0, gy0, w, h, u, v, taper)
    }

    // 所有对都基于同一份原有位移场算好之后再按确定顺序统一累加，结果与线程调度顺序无关
    for r0 in pairResults.compactMap({ $0 }) {
        // 逐点置信度、光流在窗口内逐行飘动，叠在一起会让接缝附近的楼边 / 窗列抖成波浪（第 5 组 Weston 楼左立面）：
        // 先把「权重 × 位移」沿竖直方向轻度平滑（σ15 行、半径 45 行），位移仍保留接缝处错台所需的局部变化
        var r = r0
        var tu = [Float](repeating: 0, count: r.u.count), tv = tu
        for k in 0..<tu.count { tu[k] = r.taper[k] * r.u[k]; tv[k] = r.taper[k] * r.v[k] }
        r.u = verticalBlur(tu, w: r.w, h: r.h, sigma: 60, maxRadius: 180)
        r.v = tv
        for (img, sign) in [(r.i, Float(-0.5)), (r.j, Float(0.5))] {
            guard var f = fields[img] else { continue }
            for y in 0..<r.h {
                let fy = r.gy0 + y - f.y0
                guard fy >= 0 && fy < f.h else { continue }
                for x in 0..<r.w {
                    let fx = r.gx0 + x - f.x0
                    guard fx >= 0 && fx < f.w else { continue }
                    let k = y * r.w + x, s = sign * Float(G)
                    let du = s * r.u[k], dv = s * r.v[k]
                    if du == 0 && dv == 0 { continue }
                    f.dx[fy * f.w + fx] += du
                    f.dy[fy * f.w + fx] += dv
                }
            }
            fields[img] = f
        }
    }
}

/// 方窗均值（半径 r，边界截断），积分图实现
private func boxMean(_ a: [Float], w: Int, h: Int, r: Int) -> [Float] {
    let W = w + 1
    var I = [Double](repeating: 0, count: W * (h + 1))
    for y in 0..<h {
        var row = 0.0
        for x in 0..<w { row += Double(a[y * w + x]); I[(y + 1) * W + x + 1] = I[y * W + x + 1] + row }
    }
    var o = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
        let y0 = max(0, y - r), y1 = min(h, y + r + 1)
        for x in 0..<w {
            let x0 = max(0, x - r), x1 = min(w, x + r + 1)
            let sum = I[y1 * W + x1] - I[y0 * W + x1] - I[y1 * W + x0] + I[y0 * W + x0]
            o[y * w + x] = Float(sum / Double((y1 - y0) * (x1 - x0)))
        }
    }
    return o
}

/// 逐点置信度：只在“强结构处对齐后明显更吻合”的地方保留位移。
/// 整对（或整条接缝）验证通过后，同一区域里无稳定结构的地方（水面）、或两张图内容本来就不同的地方（走动的人），
/// 光流也会按噪声或错误匹配拉扯，纹理被扭成漩涡、人被移走或抹掉。这里在每点 13×13 窗口里单独验证：
/// 窗口里没有强结构、或对齐后没有明显改善（人移动了，对齐前后差异都大）就把位移权重降到 0，再平滑过渡。
/// 返回 0…1 的权重。
func flowConfidence(_ I0: [Float], _ V0: [Float], _ I1: [Float], _ V1: [Float], u: [Float], v: [Float], w: Int, h: Int) -> [Float] {
    let N = w * h
    var sc = [Float](repeating: 0, count: N), s0 = sc, s1 = sc
    for y in 1..<(h - 1) { for x in 1..<(w - 1) {
        let k = y * w + x
        guard V0[k] > 0, V1[k] > 0, V0[k - 1] > 0, V0[k + 1] > 0, V0[k - w] > 0, V0[k + w] > 0 else { continue }
        let gx = I0[k + 1] - I0[k - 1], gy = I0[k + w] - I0[k - w]
        if gx * gx + gy * gy < 0.01 { continue }
        sc[k] = 1
        s0[k] = abs(I1[k] - I0[k])
        let sx = min(max(Float(x) + u[k], 0), Float(w - 1)), sy = min(max(Float(y) + v[k], 0), Float(h - 1))
        s1[k] = abs(bilinear(I1, w, h, sx, sy) - I0[k])
    } }
    let cr = 6, win = Float((2 * cr + 1) * (2 * cr + 1))
    let mc = boxMean(sc, w: w, h: h, r: cr), m0 = boxMean(s0, w: w, h: h, r: cr), m1 = boxMean(s1, w: w, h: h, r: cr)
    var conf = [Float](repeating: 0, count: N)
    for k in 0..<N where mc[k] * win >= 6 && m1[k] < 0.65 * m0[k] { conf[k] = 1 }
    return boxMean(boxMean(conf, w: w, h: h, r: 8), w: w, h: h, r: 8)
}

/// 只沿竖直方向的高斯模糊（边界截断并归一化），窗口半径最多 maxRadius 行：
/// 远处的塔与下方很远的前景楼不会互相混合，而楼边附近（树叶遮挡处）的位移仍被充分平均
private func verticalBlur(_ a: [Float], w: Int, h: Int, sigma: Float, maxRadius: Int = 500) -> [Float] {
    if let g = GPUExtra.shared, let r = g.verticalBlur(a, w: w, h: h, sigma: sigma, maxRadius: maxRadius) { return r }
    guard w > 0, h > 0, sigma > 0 else { return a }
    let r = min(Int(ceil(3 * sigma)), maxRadius)
    var k = [Float](repeating: 0, count: 2 * r + 1)
    for i in -r...r { k[i + r] = expf(-Float(i * i) / (2 * sigma * sigma)) }
    // 预计算每行的归一化核（边界截断权重之和仅与 y 有关，与列无关）
    let span = 2 * r + 1
    var rowW = [Float](repeating: 0, count: h * span)
    var rowRange = [(Int, Int)](repeating: (0, 0), count: h)
    for y in 0..<h {
        let y0 = max(0, y - r), y1 = min(h - 1, y + r)
        rowRange[y] = (y0, y1)
        var ws: Float = 0
        for yy in y0...y1 { ws += k[yy - y + r] }
        let inv = 1 / ws
        let base = y * span
        for yy in y0...y1 { rowW[base + (yy - y0)] = k[yy - y + r] * inv }
    }
    var o = [Float](repeating: 0, count: a.count)
    let colTile = 256, rowTile = 16
    let colGroups = (w + colTile - 1) / colTile
    let rowGroups = (h + rowTile - 1) / rowTile
    a.withUnsafeBufferPointer { ap in
        o.withUnsafeMutableBufferPointer { op in
            rowW.withUnsafeBufferPointer { wp in
                let A = ap.baseAddress!, O = op.baseAddress!, W = wp.baseAddress!
                parallelFor(rowGroups * colGroups) { job in
                    let rg = job / colGroups, cg = job % colGroups
                    let yr0 = rg * rowTile, yr1 = min(h, yr0 + rowTile)
                    let x0 = cg * colTile, n = min(w, x0 + colTile) - x0
                    let vlen = vDSP_Length(n)
                    for y in yr0..<yr1 {
                        let (y0, y1) = rowRange[y]
                        let dst = O + y * w + x0
                        let wBase = W + y * span
                        for yy in y0...y1 {
                            var wt = wBase[yy - y0]
                            vDSP_vsma(A + yy * w + x0, 1, &wt, dst, 1, dst, 1, vlen)
                        }
                    }
                }
            }
        }
    }
    return o
}

@inline(__always) private func bilinear(_ a: [Float], _ w: Int, _ h: Int, _ x: Float, _ y: Float) -> Float {
    let xc = min(max(x, 0), Float(w - 1)), yc = min(max(y, 0), Float(h - 1))
    let x0 = min(Int(xc), w - 1), y0 = min(Int(yc), h - 1)
    let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
    let fx = xc - Float(x0), fy = yc - Float(y0)
    return (a[y0 * w + x0] * (1 - fx) + a[y0 * w + x1] * fx) * (1 - fy) + (a[y1 * w + x0] * (1 - fx) + a[y1 * w + x1] * fx) * fy
}

/// 盒式窗口求和（半径 r，边界截断）
/// 多平面盒式求和（半径 r 的滑动窗口，先行后列）：src、tmp、dst 各为 planes 个连续的 w×h 平面
func boxSumPlanes(_ A: UnsafePointer<Float>, tmp T: UnsafeMutablePointer<Float>, into O: UnsafeMutablePointer<Float>,
                          _ w: Int, _ h: Int, _ r: Int, planes: Int) {
    let pl = w * h
    parallelFor(h * planes) { job in
        let p = job / h, y = job % h
        let a = A + p * pl, t = T + p * pl
        var s: Float = 0
        for x in 0..<min(r, w) { s += a[y * w + x] }
        for x in 0..<w {
            if x + r < w { s += a[y * w + x + r] }
            t[y * w + x] = s
            if x - r >= 0 { s -= a[y * w + x - r] }
        }
    }
    // 列方向：按列分块，块内逐行推进一整排列和（每列的加减顺序与逐列计算相同，结果逐位一致，但访问连续）
    let cw = 256, groups = (w + cw - 1) / cw
    parallelFor(groups * planes) { job in
        let p = job / groups, g = job % groups
        let t = T + p * pl, o = O + p * pl
        let x0 = g * cw, n = min(w, x0 + cw) - x0
        let s = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { s.deallocate() }
        s.initialize(repeating: 0, count: n)
        for y in 0..<min(r, h) { let row = t + y * w + x0; for x in 0..<n { s[x] += row[x] } }
        for y in 0..<h {
            if y + r < h { let row = t + (y + r) * w + x0; for x in 0..<n { s[x] += row[x] } }
            let orow = o + y * w + x0
            for x in 0..<n { orow[x] = s[x] }
            if y - r >= 0 { let row = t + (y - r) * w + x0; for x in 0..<n { s[x] -= row[x] } }
        }
    }
}

/// 9 个数的中值（固定比较交换网络，结果与排序后取第 5 个相同）
@inline(__always) private func median9(_ a0: Float, _ a1: Float, _ a2: Float, _ a3: Float, _ a4: Float,
                                      _ a5: Float, _ a6: Float, _ a7: Float, _ a8: Float) -> Float {
    var p0 = a0, p1 = a1, p2 = a2, p3 = a3, p4 = a4, p5 = a5, p6 = a6, p7 = a7, p8 = a8
    @inline(__always) func s(_ a: inout Float, _ b: inout Float) { if a > b { swap(&a, &b) } }
    s(&p1, &p2); s(&p4, &p5); s(&p7, &p8); s(&p0, &p1); s(&p3, &p4); s(&p6, &p7)
    s(&p1, &p2); s(&p4, &p5); s(&p7, &p8); s(&p0, &p3); s(&p5, &p8); s(&p4, &p7)
    s(&p3, &p6); s(&p1, &p4); s(&p2, &p5); s(&p4, &p7); s(&p4, &p2); s(&p6, &p4)
    s(&p4, &p2)
    return p4
}

private func median3(_ a: [Float], _ w: Int, _ h: Int) -> [Float] {
    var o = a
    if h < 3 || w < 3 { return o }
    o.withUnsafeMutableBufferPointer { op in
        let O = op.baseAddress!
        a.withUnsafeBufferPointer { ap in
            let A = ap.baseAddress!
            parallelFor(h - 2) { yy in
                let y = yy + 1
                for x in 1..<(w - 1) {
                    let r0 = A + (y - 1) * w + x, r1 = r0 + w, r2 = r1 + w
                    O[y * w + x] = median9(r0[-1], r0[0], r0[1], r1[-1], r1[0], r1[1], r2[-1], r2[0], r2[1])
                }
            }
        }
    }
    return o
}
