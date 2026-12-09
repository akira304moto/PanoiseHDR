import Foundation
import Accelerate
import simd

/// 特征点（全分辨率像素坐标）与 64 维归一化描述子
struct FeatureSet {
    var pts: [Vec2] = []
    var desc: [Float] = []   // n * 64
    var count: Int { pts.count }
}

private let descDim = 64

/// 在低分辨率灰度图上检测特征。先做柱面预投影，使水平摇摄的重叠区近似平移，提高描述子匹配的稳定性。
/// - k: 低分辨率到全分辨率的整数缩放因子
func detectFeatures(gray: [Float], w: Int, h: Int, focalLo f: Double, k: Int, maxFeatures: Int = 2500) -> FeatureSet {
    let cxl = Double(w - 1) / 2, cyc = Double(h - 1) / 2

    // 柱面坐标 (X,Y) -> 原图坐标
    func toSource(_ X: Double, _ Y: Double) -> Vec2? {
        let th = (X - cxl) / f
        if abs(th) >= .pi / 2 - 0.01 { return nil }
        let x = f * tan(th)
        let y = (Y - cyc) * sqrt(x * x + f * f) / f
        return Vec2(x + cxl, y + cyc)
    }

    var cyl = [Float](repeating: 0, count: w * h)
    var valid = [Bool](repeating: false, count: w * h)
    gray.withUnsafeBufferPointer { gp in
        cyl.withUnsafeMutableBufferPointer { cp in
            valid.withUnsafeMutableBufferPointer { vp in
                let g = gp.baseAddress!, c = cp.baseAddress!, v = vp.baseAddress!
                parallelFor(h) { Y in
                    for X in 0..<w {
                        guard let s = toSource(Double(X), Double(Y)),
                              s.x >= 0, s.y >= 0, s.x <= Double(w - 1), s.y <= Double(h - 1) else { continue }
                        c[Y * w + X] = sampleBilinear(g, w, h, Float(s.x), Float(s.y))
                        v[Y * w + X] = true
                    }
                }
            }
        }
    }

    // Shi-Tomasi 角点响应
    let b = gaussianBlur(cyl, w: w, h: h, sigma: 1.0)
    var ixx = [Float](repeating: 0, count: w * h), iyy = ixx, ixy = ixx
    for y in 1..<(h - 1) {
        for x in 1..<(w - 1) {
            let i = y * w + x
            let gx = (b[i + 1] - b[i - 1]) * 0.5, gy = (b[i + w] - b[i - w]) * 0.5
            ixx[i] = gx * gx; iyy[i] = gy * gy; ixy[i] = gx * gy
        }
    }
    let sxx = gaussianBlur(ixx, w: w, h: h, sigma: 1.5)
    let syy = gaussianBlur(iyy, w: w, h: h, sigma: 1.5)
    let sxy = gaussianBlur(ixy, w: w, h: h, sigma: 1.5)
    var resp = [Float](repeating: 0, count: w * h)
    var maxR: Float = 0
    for i in 0..<(w * h) {
        let a = (sxx[i] + syy[i]) * 0.5
        let d = (sxx[i] - syy[i]) * 0.5
        let r = a - sqrtf(d * d + sxy[i] * sxy[i])
        resp[i] = r
        maxR = max(maxR, r)
    }
    // 阈值跟这张照片自己的噪声水平挂钩：平坦区和噪声区占画面绝大部分，响应的中位数就是噪声底，取它的 30 倍。
    // 不再相对“最强响应”：一两处亮的云边或灯光会把最强响应拉得很高，暗部山脉、烟囱被整体挡掉（日落照片常只剩几十个点）。
    // 上限不超过最强响应的 0.2%（纹理丰富的照片本来就够用），下限 0.01% 防止纯噪声过检；
    // 水面波纹、船这类会动的点即使进来，也由平差后的剔除再求解去掉
    var sample: [Float] = []
    sample.reserveCapacity(w * h / 7 + 1)
    for i in stride(from: 0, to: w * h, by: 7) where valid[i] { sample.append(resp[i]) }
    sample.sort()
    let noiseFloor = sample.isEmpty ? 0 : sample[sample.count / 2]
    let thr = max(1e-7, min(maxR * 0.002, max(maxR * 0.0001, noiseFloor * 30)))

    // 描述子采样范围 ±10.5，再留余量
    let border = 14
    func supportValid(_ x: Int, _ y: Int) -> Bool {
        for dy in [-13, 0, 13] { for dx in [-13, 0, 13] {
            let xx = x + dx, yy = y + dy
            if xx < 0 || yy < 0 || xx >= w || yy >= h || !valid[yy * w + xx] { return false }
        } }
        return true
    }

    // 非极大值抑制 + 网格分桶，保证特征在画面中分布均匀
    let cell = 32
    let gw = (w + cell - 1) / cell, gh = (h + cell - 1) / cell
    var buckets = [[(Float, Int, Int)]](repeating: [], count: gw * gh)
    if h > 2 * border && w > 2 * border {
        for y in border..<(h - border) {
            for x in border..<(w - border) {
                let r = resp[y * w + x]
                if r < thr { continue }
                var isMax = true
                outer: for dy in -3...3 { for dx in -3...3 where dx != 0 || dy != 0 {
                    if resp[(y + dy) * w + x + dx] > r { isMax = false; break outer }
                } }
                if !isMax || !supportValid(x, y) { continue }
                buckets[(y / cell) * gw + x / cell].append((r, x, y))
            }
        }
    }
    let perCell = max(2, maxFeatures / max(1, gw * gh) + 2)
    var cands: [(Float, Int, Int)] = []
    for var bk in buckets where !bk.isEmpty {
        bk.sort { $0.0 > $1.0 }
        cands.append(contentsOf: bk.prefix(perCell))
    }
    cands.sort { $0.0 > $1.0 }
    if cands.count > maxFeatures { cands = Array(cands.prefix(maxFeatures)) }

    let dimg = gaussianBlur(cyl, w: w, h: h, sigma: 2.0)
    var out = FeatureSet()
    out.desc.reserveCapacity(cands.count * descDim)
    dimg.withUnsafeBufferPointer { dp in
        let d = dp.baseAddress!
        for (_, x, y) in cands {
            // 抛物线拟合亚像素位置
            func sub(_ m: Float, _ c: Float, _ p: Float) -> Float {
                let den = m - 2 * c + p
                return abs(den) > 1e-12 ? max(-0.5, min(0.5, 0.5 * (m - p) / den)) : 0
            }
            let i = y * w + x
            let fx = Double(x) + Double(sub(resp[i - 1], resp[i], resp[i + 1]))
            let fy = Double(y) + Double(sub(resp[i - w], resp[i], resp[i + w]))

            var v = [Float](repeating: 0, count: descDim)
            var mean: Float = 0
            for j in 0..<8 { for i2 in 0..<8 {
                let sx = Float(fx) + (Float(i2) - 3.5) * 3
                let sy = Float(fy) + (Float(j) - 3.5) * 3
                let s = sampleBilinear(d, w, h, sx, sy)
                v[j * 8 + i2] = s; mean += s
            } }
            mean /= Float(descDim)
            var nrm: Float = 0
            for t in 0..<descDim { v[t] -= mean; nrm += v[t] * v[t] }
            nrm = sqrtf(nrm)
            if nrm < 1e-3 { continue }
            for t in 0..<descDim { v[t] /= nrm }

            guard let src = toSource(fx, fy) else { continue }
            let full = Vec2((src.x + 0.5) * Double(k) - 0.5, (src.y + 0.5) * Double(k) - 0.5)
            out.pts.append(full)
            out.desc.append(contentsOf: v)
        }
    }
    return out
}

/// 双向最近邻 + 比值检验
func matchFeatures(_ a: FeatureSet, _ b: FeatureSet, ratio: Float = 0.8) -> [(Int, Int)] {
    let na = a.count, nb = b.count
    if na < 2 || nb < 2 { return [] }
    var bt = [Float](repeating: 0, count: descDim * nb)
    vDSP_mtrans(b.desc, 1, &bt, 1, vDSP_Length(descDim), vDSP_Length(nb))
    var sim = [Float](repeating: 0, count: na * nb)
    vDSP_mmul(a.desc, 1, bt, 1, &sim, 1, vDSP_Length(na), vDSP_Length(nb), vDSP_Length(descDim))

    var colBest = [Int](repeating: -1, count: nb)
    var colBestS = [Float](repeating: -2, count: nb)
    var rowBest = [Int](repeating: -1, count: na)
    var rowOK = [Bool](repeating: false, count: na)
    let r2 = ratio * ratio
    for i in 0..<na {
        var b1 = -1, s1: Float = -2, s2: Float = -2
        let row = i * nb
        for j in 0..<nb {
            let s = sim[row + j]
            if s > s1 { s2 = s1; s1 = s; b1 = j } else if s > s2 { s2 = s }
            if s > colBestS[j] { colBestS[j] = s; colBest[j] = i }
        }
        rowBest[i] = b1
        // 距离平方 = 2 - 2s
        rowOK[i] = b1 >= 0 && (2 - 2 * s1) < r2 * (2 - 2 * s2) && s1 > 0.6
    }
    var m: [(Int, Int)] = []
    for i in 0..<na where rowOK[i] && colBest[rowBest[i]] == i { m.append((i, rowBest[i])) }
    return m
}

/// 引导匹配：用候选旋转预测 a 中每个特征在 b 中的位置，只在附近半径内找描述子最相似者（双向一致）。
/// 树叶、波浪等重复纹理在全图范围内比值检验很难通过，限制到预测位置附近后歧义基本消失。
/// - predict: a 中全分辨率坐标 -> b 中全分辨率坐标（不在 b 内时返回 nil）
/// - 返回 (匹配对, 预测落在 b 内的 a 特征数)
func guidedMatch(_ a: FeatureSet, _ b: FeatureSet, radius: Double, minSim: Float = 0.5,
                 predict: (Vec2) -> Vec2?) -> (matches: [(Int, Int)], candidates: Int) {
    let nb = b.count
    if a.count == 0 || nb == 0 { return ([], 0) }
    // b 的特征分桶
    let cell = max(radius, 1)
    var grid: [Int: [Int]] = [:]
    @inline(__always) func key(_ x: Int, _ y: Int) -> Int { (y &+ 4096) &* 16384 &+ (x &+ 4096) }
    for j in 0..<nb {
        let p = b.pts[j]
        grid[key(Int(floor(p.x / cell)), Int(floor(p.y / cell))), default: []].append(j)
    }
    var best = [Int](repeating: -1, count: a.count)
    var bestS = [Float](repeating: -2, count: a.count)
    var colBest = [Int](repeating: -1, count: nb)
    var colBestS = [Float](repeating: -2, count: nb)
    var candidates = 0
    let r2 = radius * radius
    a.desc.withUnsafeBufferPointer { ap in
        b.desc.withUnsafeBufferPointer { bp in
            let A = ap.baseAddress!, B = bp.baseAddress!
            for i in 0..<a.count {
                guard let q = predict(a.pts[i]) else { continue }
                candidates += 1
                let gx = Int(floor(q.x / cell)), gy = Int(floor(q.y / cell))
                let xi = A + i * descDim
                for yy in (gy - 1)...(gy + 1) { for xx in (gx - 1)...(gx + 1) {
                    guard let list = grid[key(xx, yy)] else { continue }
                    for j in list where simd_length_squared(b.pts[j] - q) < r2 {
                        let yj = B + j * descDim
                        var s: Float = 0
                        for t in 0..<descDim { s += xi[t] * yj[t] }
                        if s > bestS[i] { bestS[i] = s; best[i] = j }
                        if s > colBestS[j] { colBestS[j] = s; colBest[j] = i }
                    }
                } }
            }
        }
    }
    var m: [(Int, Int)] = []
    for i in 0..<a.count where best[i] >= 0 && bestS[i] > minSim && colBest[best[i]] == i { m.append((i, best[i])) }
    return (m, candidates)
}
