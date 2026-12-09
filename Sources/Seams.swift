import Foundation
import simd

/// 半分辨率的接缝归属图：每个像素属于哪张图（65535 = 无图像）
struct SeamLabels {
    static let empty: UInt16 = .max
    let w: Int, h: Int
    var labels: [UInt16]
}

/// 内容感知接缝。
/// 1. 先按“离各自图像边缘最远”得到初始归属（Voronoi 式，接缝为直线）；
/// 2. 对每对相邻图像，在原接缝两侧的走廊内用动态规划找一条两图差异最小的路径作为新接缝。
///    海浪、行人等在两次拍摄之间移动的内容，直线接缝会把错位的波纹直接切开；新接缝会沿两图恰好吻合
///    或都处在暗部的位置绕行，切口不再明显。
/// - grays: 各图全分辨率灰度（编码域）；fields: 各图对数增益场（用于在比较前统一曝光）
func findSeams(maps: [WarpMap], boxes: [IRect], canvas: IRect, proj: Projection, scale s: Double,
               grays: [Gray16], fields: [[Float]], shifts: [DisplacementField?] = [], corridor: Int = 260,
               pre: PreXform? = nil, progress: ((Double) -> Void)? = nil) -> SeamLabels {
    let n = maps.count
    let w2 = (canvas.w + 1) / 2, h2 = (canvas.h + 1) / 2
    var labels = [UInt16](repeating: SeamLabels.empty, count: w2 * h2)

    // 半分辨率像素中心对应的世界方向
    @inline(__always) func dir(_ hx: Int, _ hy: Int) -> Vec3 {
        let X = Double(canvas.x0) + 2 * Double(hx) + 0.5, Y = Double(canvas.y0) + 2 * Double(hy) + 0.5
        if let pre { let p = pre.inverse(X, Y); return proj.inverse(p.x / s, p.y / s) }
        return proj.inverse(X / s, Y / s)
    }
    @inline(__always) func inBox(_ i: Int, _ hx: Int, _ hy: Int) -> Bool {
        let X = canvas.x0 + 2 * hx, Y = canvas.y0 + 2 * hy
        return X >= boxes[i].x0 && X < boxes[i].x1 && Y >= boxes[i].y0 && Y < boxes[i].y1
    }

    // 1. 初始归属
    labels.withUnsafeMutableBufferPointer { lp in
        let L = lp.baseAddress!
        parallelFor(h2) { hy in
            for hx in 0..<w2 {
                let d = dir(hx, hy)
                var best = SeamLabels.empty, bw = -1.0
                for i in 0..<n where inBox(i, hx, hy) {
                    guard let p = maps[i].project(d) else { continue }
                    let wgt = maps[i].weight(p)
                    if wgt > bw { bw = wgt; best = UInt16(i) }
                }
                L[hy * w2 + hx] = best
            }
        }
    }

    // 曝光统一、局部位移之后的亮度（编码域）；无效返回 nil
    func luma(_ i: Int, _ hx: Int, _ hy: Int) -> Float? {
        let X = Double(canvas.x0) + 2 * Double(hx) + 0.5, Y = Double(canvas.y0) + 2 * Double(hy) + 0.5
        var sx = X, sy = Y
        if i < shifts.count, let sf = shifts[i] {
            let (ddx, ddy) = sf.at(X, Y)
            sx += Double(ddx); sy += Double(ddy)
        }
        let q = pre?.inverse(sx, sy) ?? Vec2(sx, sy)
        let d = proj.inverse(q.x / s, q.y / s)
        guard let p = maps[i].project(d), p.x >= 2, p.y >= 2,
              p.x <= Double(grays[i].w - 3), p.y <= Double(grays[i].h - 3) else { return nil }
        var v = grays[i].px.withUnsafeBufferPointer { sampleBilinear16($0.baseAddress!, grays[i].w, grays[i].h, p.x, p.y) }
        if !fields[i].isEmpty {
            let g = logGainAt(fields[i], u: Float(p.x / Double(grays[i].w - 1)), v: Float(p.y / Double(grays[i].h - 1)))
            v = tfEncode(tfDecode(v) * expf(g.y))
        }
        return v
    }

    // 2. 找出相邻的图像对，并判断接缝走向（相邻关系主要在水平方向 → 接缝竖直）
    var horiz = [Int: Int](), vert = [Int: Int]()
    for hy in 0..<h2 {
        for hx in 0..<w2 {
            let a = labels[hy * w2 + hx]
            if a == SeamLabels.empty { continue }
            if hx + 1 < w2 { let b = labels[hy * w2 + hx + 1]; if b != SeamLabels.empty && b != a { horiz[(Int(min(a, b)) << 16) | Int(max(a, b)), default: 0] += 1 } }
            if hy + 1 < h2 { let b = labels[(hy + 1) * w2 + hx]; if b != SeamLabels.empty && b != a { vert[(Int(min(a, b)) << 16) | Int(max(a, b)), default: 0] += 1 } }
        }
    }
    let pairs = Set(horiz.keys).union(vert.keys).sorted()

    for (n, key) in pairs.enumerated() {
        progress?(Double(n) / Double(pairs.count))
        let i = UInt16(key >> 16), j = UInt16(key & 0xFFFF)
        let vertical = (horiz[key] ?? 0) >= (vert[key] ?? 0)   // 接缝竖直：沿行推进，在列方向搜索
        // 统一成 (a: 沿接缝方向, b: 跨接缝方向) 的坐标
        let A = vertical ? h2 : w2, B = vertical ? w2 : h2
        @inline(__always) func idx(_ a: Int, _ b: Int) -> Int { vertical ? a * w2 + b : b * w2 + a }
        @inline(__always) func hxy(_ a: Int, _ b: Int) -> (Int, Int) { vertical ? (b, a) : (a, b) }

        // 每一行（沿接缝方向）中 i/j 交界的位置
        var cross = [Int](repeating: -1, count: A)
        var firstSide = [UInt16: Int]()
        for a in 0..<A {
            for b in 0..<(B - 1) {
                let p = labels[idx(a, b)], q = labels[idx(a, b + 1)]
                if (p == i && q == j) || (p == j && q == i) { cross[a] = b; firstSide[p, default: 0] += 1; break }
            }
        }
        let rows = (0..<A).filter { cross[$0] >= 0 }
        guard let aMin = rows.first, let aMax = rows.last, rows.count >= 8 else { continue }
        let near = (firstSide[i] ?? 0) >= (firstSide[j] ?? 0) ? i : j    // 交界处较小 b 一侧的图像
        let far = near == i ? j : i
        // 中间缺失的行用相邻值补齐
        var last = cross[aMin]
        for a in aMin...aMax { if cross[a] < 0 { cross[a] = last } else { last = cross[a] } }

        // 代价由两部分组成：
        //  · 细节：曝光统一后的亮度差及其梯度——接缝走在两图恰好吻合的地方；
        //  · 大尺度：带符号亮度差的局部平均（约 16 / 64 像素范围）。移动的波纹平均后相互抵消，
        //    而礁石上的浪花、行人等成块的差异不会。多频段融合会把接缝附近的中低频混合，
        //    接缝离这类差异太近就会留下半透明鬼影，因此要让接缝远离它们。
        let C = corridor, span = 2 * C + 1
        let rowsN = aMax - aMin + 1
        var D = [Float](repeating: .nan, count: rowsN * span)
        var E = [Float](repeating: 0, count: rowsN * span)
        E.withUnsafeMutableBufferPointer { ep in
        let Ep = ep.baseAddress!
        D.withUnsafeMutableBufferPointer { dp in
            let Dp = dp.baseAddress!
            parallelFor(rowsN) { r in
                let a = aMin + r, b0 = cross[a] - C
                for k in 0..<span {
                    let b = b0 + k
                    guard b >= 0 && b < B else { continue }
                    let (hx, hy) = hxy(a, b)
                    let lb = labels[hy * w2 + hx]
                    guard lb == i || lb == j else { continue }
                    if let li = luma(Int(i), hx, hy), let lj = luma(Int(j), hx, hy) {
                        Dp[r * span + k] = li - lj
                        // 边缘强度：两图中较大的梯度（沿两个方向）。护栏、路沿这类细长结构在两图里
                        // 因视差错开几个像素，接缝从上面切过去就会留下错台；加上这一项让接缝走在平滑区域
                        let (hx2, hy2) = hxy(a, b + 1), (hx3, hy3) = hxy(a + 1, b)
                        var g: Float = 0
                        if let ni = luma(Int(i), hx2, hy2), let nj = luma(Int(j), hx2, hy2) { g = max(abs(ni - li), abs(nj - lj)) }
                        if let ni = luma(Int(i), hx3, hy3), let nj = luma(Int(j), hx3, hy3) { g = max(g, max(abs(ni - li), abs(nj - lj))) }
                        Ep[r * span + k] = g
                    }
                }
            }
        }
        }
        let m8 = boxMeanIgnoringNaN(D, rows: rowsN, cols: span, r: 8)
        let m32 = boxMeanIgnoringNaN(D, rows: rowsN, cols: span, r: 32)
        let edgeWeight: Float = 4.0
        var cost = [Float](repeating: 1, count: rowsN * span)
        for r in 0..<rowsN {
            for k in 0..<span {
                let dk = D[r * span + k]
                guard !dk.isNaN else { continue }
                let nb = k + 1 < span ? D[r * span + k + 1] : dk
                let dn = nb.isNaN ? dk : nb
                cost[r * span + k] = abs(dk) + 0.5 * abs(dn - dk) + 2 * abs(m8[r * span + k]) + 4 * abs(m32[r * span + k]) + edgeWeight * E[r * span + k]
            }
        }

        // 动态规划：每行最多横移 maxStep 个像素，横移时把横向经过的像素代价也计入，并有轻微惩罚（避免锯齿）。
        // 只允许横移 1 像素时接缝最多 45° 倾斜，无法绕过树梢，只能斜着从树上切过去：
        // 切掉的树不见了，另一张图里它周围的光晕（手机局部色调映射在暗物体旁留下的亮边）却留在海面上，
        // 形成一道斜向的亮痕。放宽后接缝可以沿海面绕过树梢，每棵树连同光晕都完整地取自同一张图
        let pen: Float = 0.002
        let maxStep = 6
        var acc = [Float](repeating: 0, count: rowsN * span)
        var from = [Int8](repeating: 0, count: rowsN * span)
        var prefix = [Float](repeating: 0, count: span + 1)   // 当前行代价的前缀和
        for k in 0..<span { acc[k] = cost[k] }
        for r in 1..<max(rowsN, 1) {
            let shift = cross[aMin + r] - cross[aMin + r - 1]   // 走廊随原接缝移动
            for k in 0..<span { prefix[k + 1] = prefix[k] + cost[r * span + k] }
            for k in 0..<span {
                var best = Float.infinity, arg: Int8 = 0
                for m in -maxStep...maxStep {
                    let kp = k + shift + m   // 上一行中对应的走廊下标
                    guard kp >= 0 && kp < span else { continue }
                    // 本行中接缝从 k 横走到上一行位置正下方所经过的像素（不含 k 本身）
                    let kq = min(max(kp - shift, 0), span - 1)
                    let lo = min(k, kq), hi = max(k, kq)
                    let lateral = hi > lo ? prefix[hi + 1] - prefix[lo] - cost[r * span + k] : 0
                    let v = acc[(r - 1) * span + kp] + lateral + Float(abs(m)) * pen
                    if v < best { best = v; arg = Int8(m) }
                }
                acc[r * span + k] = (best.isFinite ? best : 1e6) + cost[r * span + k]
                from[r * span + k] = arg
            }
        }
        var k = 0
        for kk in 1..<span where acc[(rowsN - 1) * span + kk] < acc[(rowsN - 1) * span + k] { k = kk }
        var seam = [Int](repeating: 0, count: rowsN)
        for r in stride(from: rowsN - 1, through: 0, by: -1) {
            seam[r] = cross[aMin + r] - C + k
            if r > 0 {
                let shift = cross[aMin + r] - cross[aMin + r - 1]
                k = k + shift + Int(from[r * span + k])
                k = min(max(k, 0), span - 1)
            }
        }

        // 按新接缝重新归属走廊内属于 i/j 的像素
        for r in 0..<rowsN {
            let a = aMin + r, b0 = cross[a] - C
            for kk in 0..<span {
                let b = b0 + kk
                guard b >= 0 && b < B else { continue }
                let id = idx(a, b)
                let lb = labels[id]
                guard lb == i || lb == j else { continue }
                labels[id] = b < seam[r] ? near : far
            }
        }
    }
    return SeamLabels(w: w2, h: h2, labels: labels)
}

/// 盒式平均（忽略 NaN）
private func boxMeanIgnoringNaN(_ a: [Float], rows: Int, cols: Int, r: Int) -> [Float] {
    // 积分图
    var S = [Double](repeating: 0, count: (rows + 1) * (cols + 1)), N = S
    for y in 0..<rows {
        var rs = 0.0, rn = 0.0
        for x in 0..<cols {
            let v = a[y * cols + x]
            if !v.isNaN { rs += Double(v); rn += 1 }
            S[(y + 1) * (cols + 1) + x + 1] = S[y * (cols + 1) + x + 1] + rs
            N[(y + 1) * (cols + 1) + x + 1] = N[y * (cols + 1) + x + 1] + rn
        }
    }
    var out = [Float](repeating: 0, count: rows * cols)
    for y in 0..<rows {
        let y0 = max(0, y - r), y1 = min(rows, y + r + 1)
        for x in 0..<cols {
            let x0 = max(0, x - r), x1 = min(cols, x + r + 1)
            let s = S[y1 * (cols + 1) + x1] - S[y0 * (cols + 1) + x1] - S[y1 * (cols + 1) + x0] + S[y0 * (cols + 1) + x0]
            let n = N[y1 * (cols + 1) + x1] - N[y0 * (cols + 1) + x1] - N[y1 * (cols + 1) + x0] + N[y0 * (cols + 1) + x0]
            out[y * cols + x] = n > 0 ? Float(s / n) : 0
        }
    }
    return out
}
