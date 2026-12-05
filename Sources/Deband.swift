import Foundation

/// 去色带（消除色彩断层）：原片是 8 位 JPEG/HEIC，YCbCr 每跳一级，R、B 就跳 1.4～1.8 级；
/// 大面积平滑天空里这些台阶间距 30～100 像素，形成一条条色带。做法：
/// 1. 4×4 块统计均值与像素级高通；高通小的块算平坦（台阶只在一行上有响应），海面、云、礁石、枝条等纹理不算。
/// 2. 只用平坦块做大半径归一化模糊（低分辨率上三遍盒式，全分辨率 σ ≈ 48 像素，能跨过好几级台阶）：
///    非平坦块不参与平均，塔楼等边缘不会渗进旁边的天空。盒式均值在线性渐变上等于中心值，渐变本身保留。
/// 3. 双线性插值回全分辨率，只替换「所在块平坦、周围大部分平坦、且与平均相差不到几级」的像素，其余（真实细节）不动。
/// P：三个平面（编码域 0–1，平面间隔 planeStride）；C：融合权重，≤ 0 为画布外
func debandPlanes(_ P: UnsafeMutablePointer<Float>, planeStride cpl: Int, w: Int, h: Int,
                  coverage C: UnsafePointer<Float>, scale: Double) {
    let f = 4
    let lw = (w + f - 1) / f, lh = (h + f - 1) / f, ln = lw * lh
    guard lw > 2, lh > 2 else { return }
    let low = UnsafeMutablePointer<Float>.allocate(capacity: 5 * ln)   // 3 个通道的均值×平坦度、平坦度（模糊用，之后改存周围平坦比例的门控）、所在块平坦度（门控用）
    let tmp = UnsafeMutablePointer<Float>.allocate(capacity: ln)
    defer { low.deallocate(); tmp.deallocate() }
    let flatB = low + 3 * ln, flatG = low + 4 * ln
    let lv: Float = 1 / 255
    // 1. 块统计：均值，以及像素级高通（与 3×3 邻域均值之差，取最大通道）的块平均。
    //    线性渐变的高通为 0；一级台阶只在台阶那一行有约 0.6 级响应，块平均 ≈ 0.25 级；天空噪点约 0.2 级；
    //    礁石、枝条、栏杆处处有响应（多在 0.4 级以上）。标准差分不开「跨台阶的天空块」与「暗处弱纹理」，高通可以
    parallelFor(lh) { by in
        for bx in 0..<lw {
            let x0 = bx * f, y0 = by * f, x1 = min(x0 + f, w), y1 = min(y0 + f, h)
            var s = SIMD3<Float>(repeating: 0)
            var hp: Float = 0, n: Float = 0, outside = false
            for y in y0..<y1 {
                let ya = max(y - 1, 0), yb = min(y + 1, h - 1)
                for x in x0..<x1 {
                    let i = y * w + x
                    if C[i] <= 0 { outside = true; continue }
                    let xa = max(x - 1, 0), xb = min(x + 1, w - 1)
                    var m: Float = 0
                    for c in 0..<3 {
                        let Q = P + c * cpl
                        let r0 = Q[ya * w + xa] + Q[ya * w + x] + Q[ya * w + xb]
                        let r1 = Q[y * w + xa] + Q[i] + Q[y * w + xb]
                        let r2 = Q[yb * w + xa] + Q[yb * w + x] + Q[yb * w + xb]
                        let v = Q[i]
                        s[c] += v
                        m = max(m, abs(v - (r0 + r1 + r2) * (1 / 9)))
                    }
                    hp += m; n += 1
                }
            }
            let o = by * lw + bx
            if outside || n == 0 { flatB[o] = 0; for c in 0..<3 { low[c * ln + o] = 0 }; continue }
            let m = s / n
            // 高通块平均 ≤ 0.3 级为平坦，≥ 0.45 级为纹理（第 2 组：天空块 99% < 0.45，礁石块 75% > 0.39）
            let fl = min(max((0.45 * lv - hp / n) / (0.15 * lv), 0), 1)
            flatB[o] = fl
            for c in 0..<3 { low[c * ln + o] = m[c] * fl }
        }
    }
    memcpy(flatG, flatB, ln * MemoryLayout<Float>.size)
    // 2. 归一化模糊：分子（均值×平坦度）与分母（平坦度）同样模糊，相除
    let r = max(3, Int((12 * scale).rounded()))
    for k in 0..<4 { for _ in 0..<3 { boxBlur(src: low + k * ln, dst: low + k * ln, tmp: tmp, w: lw, h: lh, r: r) } }
    // 门控用的平坦度取 3×3 块内最小值（腐蚀）：纹理块旁边的像素也不动，细枝、铁丝不被抹掉；插值时再平滑过渡
    memcpy(tmp, flatG, ln * MemoryLayout<Float>.size)
    parallelFor(lh) { y in
        for x in 0..<lw {
            var m: Float = 1
            for j in max(y - 1, 0)...min(y + 1, lh - 1) { for i in max(x - 1, 0)...min(x + 1, lw - 1) { m = min(m, tmp[j * lw + i]) } }
            flatG[y * lw + x] = m
        }
    }
    parallelFor((ln + 65535) / 65536) { k in
        for i in (k * 65536)..<min(ln, (k + 1) * 65536) {
            let d = flatB[i]
            // 分母 = 周围平坦块的比例：大部分是平坦块（天空）才处理，纹理区里零星的平坦块不动
            // 塔楼紧邻的天空约一半平坦，也要处理：≥ 0.3 全开，≤ 0.12 关
            if d > 0.12 { let inv = 1 / d; for c in 0..<3 { low[c * ln + i] *= inv }; flatB[i] = min((d - 0.12) / 0.18, 1) } else { flatB[i] = 0 }
        }
    }
    // 3. 插值回全分辨率并按差值门控：≤ 2 级全换（台阶最多约 1.8 级），≥ 3.5 级不动
    let full: Float = 2 * lv, zero: Float = 3.5 * lv
    parallelFor(h) { y in
        let fy = (Float(y) + 0.5) / Float(f) - 0.5
        let y0 = min(max(Int(fy.rounded(.down)), 0), lh - 1), y1 = min(y0 + 1, lh - 1)
        let ty = min(max(fy - Float(y0), 0), 1)
        for x in 0..<w {
            let i = y * w + x
            if C[i] <= 0 { continue }
            let fx = (Float(x) + 0.5) / Float(f) - 0.5
            let x0 = min(max(Int(fx.rounded(.down)), 0), lw - 1), x1 = min(x0 + 1, lw - 1)
            let tx = min(max(fx - Float(x0), 0), 1)
            let a = y0 * lw + x0, b = y0 * lw + x1, c2 = y1 * lw + x0, d2 = y1 * lw + x1
            let wa = (1 - tx) * (1 - ty), wb = tx * (1 - ty), wc = (1 - tx) * ty, wd = tx * ty
            // 四个角里有没有效平均值的（附近全是纹理）就不动
            if flatB[a] == 0 || flatB[b] == 0 || flatB[c2] == 0 || flatB[d2] == 0 { continue }
            let g = (flatG[a] * wa + flatG[b] * wb + flatG[c2] * wc + flatG[d2] * wd)
                * (flatB[a] * wa + flatB[b] * wb + flatB[c2] * wc + flatB[d2] * wd)
            if g <= 0 { continue }
            var diff = SIMD3<Float>(repeating: 0)
            for c in 0..<3 {
                let L = low + c * ln
                diff[c] = L[a] * wa + L[b] * wb + L[c2] * wc + L[d2] * wd - P[c * cpl + i]
            }
            let dm = max(abs(diff[0]), max(abs(diff[1]), abs(diff[2])))
            let wt = g * min(max((zero - dm) / (zero - full), 0), 1)
            if wt <= 0 { continue }
            for c in 0..<3 { P[c * cpl + i] += wt * diff[c] }
        }
    }
}

/// 盒式模糊（滑动求和，边界钳位）。dst 可与 src 相同；tmp 为 w*h 临时区
private func boxBlur(src: UnsafePointer<Float>, dst: UnsafeMutablePointer<Float>, tmp: UnsafeMutablePointer<Float>, w: Int, h: Int, r: Int) {
    let norm = 1 / Float(2 * r + 1)
    // 横向
    parallelFor(h) { y in
        let s = src + y * w, o = tmp + y * w
        var acc: Float = 0
        for i in -r...r { acc += s[min(max(i, 0), w - 1)] }
        for x in 0..<w {
            o[x] = acc * norm
            acc += s[min(x + r + 1, w - 1)] - s[max(x - r, 0)]
        }
    }
    // 纵向：按 64 列一组处理，保持访存连续
    let group = 64
    parallelFor((w + group - 1) / group) { g in
        let x0 = g * group, gw = min(group, w - x0)
        var acc = [Float](repeating: 0, count: gw)
        for i in -r...r {
            let row = tmp + min(max(i, 0), h - 1) * w + x0
            for c in 0..<gw { acc[c] += row[c] }
        }
        for y in 0..<h {
            let o = dst + y * w + x0
            let add = tmp + min(y + r + 1, h - 1) * w + x0, sub = tmp + max(y - r, 0) * w + x0
            for c in 0..<gw { o[c] = acc[c] * norm; acc[c] += add[c] - sub[c] }
        }
    }
}
