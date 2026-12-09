import Foundation
import simd
import Accelerate

// 每张图一个平滑增益场：gx × gy 网格节点，节点值为对数增益，双线性插值
let gainGridX = 16, gainGridY = 12
private let nodesPerImage = gainGridX * gainGridY

@inline(__always) private func bilinearNodes(_ u: Float, _ v: Float) -> (Int, Int, Float, Float) {
    let fx = min(max(u, 0), 1) * Float(gainGridX - 1), fy = min(max(v, 0), 1) * Float(gainGridY - 1)
    let x0 = min(Int(fx), gainGridX - 2), y0 = min(Int(fy), gainGridY - 2)
    return (x0, y0, fx - Float(x0), fy - Float(y0))
}

/// 取某源图归一化坐标处的 RGB 对数增益
@inline(__always) func logGainAt(_ field: [Float], u: Float, v: Float) -> SIMD3<Float> {
    let (x0, y0, tx, ty) = bilinearNodes(u, v)
    var g = SIMD3<Float>(repeating: 0)
    field.withUnsafeBufferPointer { fp in
        let f = fp.baseAddress!
        for c in 0..<3 {
            let b = c * nodesPerImage + y0 * gainGridX + x0
            let a00 = f[b], a10 = f[b + 1], a01 = f[b + gainGridX], a11 = f[b + gainGridX + 1]
            g[c] = (a00 + (a10 - a00) * tx) * (1 - ty) + (a01 + (a11 - a01) * tx) * ty
        }
    }
    return g
}

/// 取某源图归一化坐标处的 RGB 线性增益
@inline(__always) func gainAt(_ field: [Float], u: Float, v: Float) -> SIMD3<Float> {
    let (x0, y0, tx, ty) = bilinearNodes(u, v)
    var g = SIMD3<Float>(repeating: 0)
    for c in 0..<3 {
        let b = c * nodesPerImage
        let a00 = field[b + y0 * gainGridX + x0], a10 = field[b + y0 * gainGridX + x0 + 1]
        let a01 = field[b + (y0 + 1) * gainGridX + x0], a11 = field[b + (y0 + 1) * gainGridX + x0 + 1]
        g[c] = expf((a00 + (a10 - a00) * tx) * (1 - ty) + (a01 + (a11 - a01) * tx) * ty)
    }
    return g
}

/// 在对数域求解：重叠处 log g_i + log I_i = log g_j + log I_j，加节点间平滑项和弱零先验。
/// 每个通道独立，可同时修正曝光差异、暗角/局部色调映射差异和白平衡漂移。
/// - vals[i]: 低分辨率画布上的线性 RGB（3 个平面，无效为 -1）；uv[i]: 对应源图归一化坐标
/// - singleChannel：三个平面相同（如 HDR 强度）时只解一个通道，结果复制到三个通道
func solveGainFields(vals: [[Float]], uv: [[Float]], plane: Int, count n: Int, singleChannel: Bool = false) -> [[Float]] {
    let N = n * nodesPerImage
    var result = [[Float]](repeating: [Float](repeating: 0, count: 3 * nodesPerImage), count: n)
    // 收集重叠样本：按图像对 (i, j) 分桶，保证同对像素沿扫描线连续，8×8 局部块绝大多数样本命中同一单元
    var pairBuckets = [[Int32]](repeating: [], count: n * n)
    var totalSamples = 0
    var here: [Int] = []
    here.reserveCapacity(n)
    for t in 0..<plane {
        here.removeAll(keepingCapacity: true)
        for i in 0..<n where vals[i][t] >= 0 { here.append(i) }
        if here.count < 2 { continue }
        for a in 0..<here.count {
            let ia = here[a]
            for b in (a + 1)..<here.count {
                pairBuckets[ia * n + here[b]].append(Int32(t))
                totalSamples += 1
            }
        }
    }
    if totalSamples == 0 { return result }
    let lock = NSLock()
    parallelFor(singleChannel ? 1 : 3) { c in
        // 预先算好每个样本的观测值与 8 个节点的插值权重
        var obsD: [Double] = [], obsIdx: [Int32] = [], obsW: [Double] = []
        obsD.reserveCapacity(totalSamples); obsIdx.reserveCapacity(8 * totalSamples); obsW.reserveCapacity(8 * totalSamples)
        @inline(__always) func appendNodes(_ img: Int, _ sign: Double, _ t: Int) {
            let (x0, y0, tx, ty) = bilinearNodes(uv[img][2 * t], uv[img][2 * t + 1])
            let base = Int32(img * nodesPerImage + y0 * gainGridX + x0)
            obsIdx.append(base); obsIdx.append(base + 1)
            obsIdx.append(base + Int32(gainGridX)); obsIdx.append(base + Int32(gainGridX) + 1)
            obsW.append(sign * Double((1 - tx) * (1 - ty))); obsW.append(sign * Double(tx * (1 - ty)))
            obsW.append(sign * Double((1 - tx) * ty)); obsW.append(sign * Double(tx * ty))
        }
        for i in 0..<n {
            let viPlane = vals[i]
            for j in (i + 1)..<n {
                let bucket = pairBuckets[i * n + j]
                if bucket.isEmpty { continue }
                let vjPlane = vals[j]
                for t32 in bucket {
                    let t = Int(t32)
                    let vi = viPlane[c * plane + t], vj = vjPlane[c * plane + t]
                    // 跳过过暗（噪声）和接近剪切的像素
                    guard vi > 0.004, vj > 0.004, vi < 0.9, vj < 0.9 else { continue }
                    obsD.append(Double(min(max(logf(vj) - logf(vi), -0.8), 0.8)))
                    appendNodes(i, 1.0, t)
                    appendNodes(j, -1.0, t)
                }
            }
        }
        let nObs = obsD.count
        if nObs < 20 { return }

        // 构建一次稀疏 CSR 结构（跳过稠密 N×N 矩阵）
        var adj = [[Int32]](repeating: [], count: N)
        for img in 0..<n {
            for y in 0..<gainGridY {
                for xx in 0..<gainGridX {
                    let a = img * nodesPerImage + y * gainGridX + xx
                    adj[a].reserveCapacity(48)
                    adj[a].append(Int32(a))
                    if xx > 0 { adj[a].append(Int32(a - 1)) }
                    if xx + 1 < gainGridX { adj[a].append(Int32(a + 1)) }
                    if y > 0 { adj[a].append(Int32(a - gainGridX)) }
                    if y + 1 < gainGridY { adj[a].append(Int32(a + gainGridX)) }
                }
            }
        }
        var p0: Int32 = -1, p1: Int32 = -1, p2: Int32 = -1, p3: Int32 = -1
        var p4: Int32 = -1, p5: Int32 = -1, p6: Int32 = -1, p7: Int32 = -1
        obsIdx.withUnsafeBufferPointer { Ib in
            let IX = Ib.baseAddress!
            for s in 0..<nObs {
                let ix = IX + 8 * s
                if ix[0] != p0 || ix[1] != p1 || ix[2] != p2 || ix[3] != p3 ||
                   ix[4] != p4 || ix[5] != p5 || ix[6] != p6 || ix[7] != p7 {
                    p0 = ix[0]; p1 = ix[1]; p2 = ix[2]; p3 = ix[3]
                    p4 = ix[4]; p5 = ix[5]; p6 = ix[6]; p7 = ix[7]
                    for a in 0..<8 {
                        let r = Int(ix[a])
                        for b in 0..<8 {
                            let col = ix[b]
                            if !adj[r].contains(col) { adj[r].append(col) }
                        }
                    }
                }
            }
        }
        var rowPtr = [Int](repeating: 0, count: N + 1)
        var colIdx: [Int32] = []
        var diagPos = [Int](repeating: 0, count: N)
        colIdx.reserveCapacity(N * 48)
        for i in 0..<N {
            var list = adj[i]
            list.sort()
            var last: Int32 = -1
            for j in list where j != last {
                if j == Int32(i) { diagPos[i] = colIdx.count }
                colIdx.append(j)
                last = j
            }
            rowPtr[i + 1] = colIdx.count
        }
        adj = []

        // 迭代重加权（Cauchy 核）：真实的曝光、暗角、白平衡差异是平滑的，能被增益场解释，残差很小；
        // 近景视差（同一位置一张是树、一张是海）、移动物体造成的差异解释不了，残差大，权重被压低。
        // 普通最小二乘会让这些样本把附近节点拉偏，在树的周围留下一块块发亮/发暗的光晕。
        var weight = [Double](repeating: 1, count: nObs)
        let sigma = 0.06
        var x = [Double](repeating: 0, count: N)
        var spVal = [Double](repeating: 0, count: colIdx.count)
        var rhs = [Double](repeating: 0, count: N)
        let stop = 1e-14

        for irls in 0..<4 {
            spVal.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            rhs.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            var used = 0.0
            // 相邻像素多半落在同一对网格单元里、涉及同样的 8 个节点：先累加到 8×8 小块，节点变化时再写进 CSR。
            spVal.withUnsafeMutableBufferPointer { Sp in
            rhs.withUnsafeMutableBufferPointer { Rb in
            obsIdx.withUnsafeBufferPointer { Ib in
            obsW.withUnsafeBufferPointer { Wb in
            obsD.withUnsafeBufferPointer { Db in
            weight.withUnsafeBufferPointer { Gb in
            rowPtr.withUnsafeBufferPointer { Rpb in
            colIdx.withUnsafeBufferPointer { Cib in
                let SP = Sp.baseAddress!, RH = Rb.baseAddress!, IX = Ib.baseAddress!, WT = Wb.baseAddress!, OD = Db.baseAddress!, WS = Gb.baseAddress!
                let RP = Rpb.baseAddress!, CI = Cib.baseAddress!
                @inline(__always) func findCol(_ r: Int, _ c: Int32) -> Int {
                    var lo = RP[r], hi = RP[r + 1] - 1
                    while lo <= hi {
                        let mid = (lo + hi) >> 1
                        let v = CI[mid]
                        if v == c { return mid }
                        if v < c { lo = mid + 1 } else { hi = mid - 1 }
                    }
                    return diagPos[r]
                }
                let blk = UnsafeMutablePointer<Double>.allocate(capacity: 64 + 8 + 8)
                defer { blk.deallocate() }
                blk.initialize(repeating: 0, count: 80)
                let br = blk + 64
                let ci = UnsafeMutableRawPointer(blk + 72).bindMemory(to: Int32.self, capacity: 8)
                ci.initialize(repeating: -1, count: 8)
                @inline(__always) func flush() {
                    guard ci[0] >= 0 else { return }
                    for a in 0..<8 {
                        let r = Int(ci[a])
                        RH[r] += br[a]; br[a] = 0
                        for b in 0..<8 { SP[findCol(r, ci[b])] += blk[a * 8 + b]; blk[a * 8 + b] = 0 }
                    }
                }
                for s in 0..<nObs {
                    let ws = WS[s]
                    if ws < 1e-3 { continue }
                    let ix = IX + 8 * s, w = WT + 8 * s
                    if ix[0] != ci[0] || ix[1] != ci[1] || ix[2] != ci[2] || ix[3] != ci[3] ||
                       ix[4] != ci[4] || ix[5] != ci[5] || ix[6] != ci[6] || ix[7] != ci[7] {
                        flush()
                        for a in 0..<8 { ci[a] = ix[a] }
                    }
                    let d = OD[s]
                    for a in 0..<8 {
                        let wa = w[a] * ws
                        br[a] += wa * d
                        let bk = blk + a * 8
                        for b in 0..<8 { bk[b] += wa * w[b] }
                    }
                    used += ws
                }
                flush()
            } } } } } } } }
            let perNode = used / Double(N)
            let lambda = 0.3 * perNode, mu = 0.002 * perNode + 1e-6
            spVal.withUnsafeMutableBufferPointer { Sp in
            rowPtr.withUnsafeBufferPointer { Rpb in
            colIdx.withUnsafeBufferPointer { Cib in
                let SP = Sp.baseAddress!, RP = Rpb.baseAddress!, CI = Cib.baseAddress!
                @inline(__always) func findCol(_ r: Int, _ c: Int32) -> Int {
                    var lo = RP[r], hi = RP[r + 1] - 1
                    while lo <= hi {
                        let mid = (lo + hi) >> 1
                        let v = CI[mid]
                        if v == c { return mid }
                        if v < c { lo = mid + 1 } else { hi = mid - 1 }
                    }
                    return diagPos[r]
                }
                for img in 0..<n {
                    for y in 0..<gainGridY {
                        for xx in 0..<gainGridX {
                            let a = img * nodesPerImage + y * gainGridX + xx
                            SP[diagPos[a]] += mu
                            if xx + 1 < gainGridX {
                                let b = a + 1
                                SP[diagPos[a]] += lambda; SP[diagPos[b]] += lambda
                                SP[findCol(a, Int32(b))] -= lambda; SP[findCol(b, Int32(a))] -= lambda
                            }
                            if y + 1 < gainGridY {
                                let b = a + gainGridX
                                SP[diagPos[a]] += lambda; SP[diagPos[b]] += lambda
                                SP[findCol(a, Int32(b))] -= lambda; SP[findCol(b, Int32(a))] -= lambda
                            }
                        }
                    }
                }
            } } }
            func spmv(_ v: [Double], _ out: inout [Double]) {
                for i in 0..<N {
                    var acc = 0.0
                    for k in rowPtr[i]..<rowPtr[i + 1] { acc += spVal[k] * v[Int(colIdx[k])] }
                    out[i] = acc
                }
            }
            // Jacobi 预处理共轭梯度（以上一轮的解为初值）
            var invDiag = [Double](repeating: 1, count: N)
            for i in 0..<N { let d = spVal[diagPos[i]]; invDiag[i] = d > 1e-30 ? 1 / d : 1 }
            var Ap = [Double](repeating: 0, count: N)
            spmv(x, &Ap)
            var r = [Double](repeating: 0, count: N), z = r, p = r
            var rr = 0.0, rz = 0.0
            for k in 0..<N {
                let rk = rhs[k] - Ap[k]
                r[k] = rk
                let zk = invDiag[k] * rk
                z[k] = zk; p[k] = zk
                rr += rk * rk
                rz += rk * zk
            }
            let rhsTol = rhs.reduce(0) { $0 + $1 * $1 } * stop
            for _ in 0..<min(4 * N, 1500) {
                if rr <= rhsTol || rz <= 0 { break }
                spmv(p, &Ap)
                var pAp = 0.0
                for k in 0..<N { pAp += p[k] * Ap[k] }
                if pAp <= 0 { break }
                let alpha = rz / pAp
                var rrNew = 0.0, rzNew = 0.0
                for k in 0..<N {
                    x[k] += alpha * p[k]
                    let rk = r[k] - alpha * Ap[k]
                    r[k] = rk
                    let zk = invDiag[k] * rk
                    z[k] = zk
                    rrNew += rk * rk
                    rzNew += rk * zk
                }
                rr = rrNew
                if rr <= rhsTol { break }
                let beta = rzNew / rz
                rz = rzNew
                for k in 0..<N { p[k] = z[k] + beta * p[k] }
            }
            if irls == 3 { break }
            for s in 0..<nObs {
                let o = 8 * s
                var pred = 0.0
                for a in 0..<8 { pred += obsW[o + a] * x[Int(obsIdx[o + a])] }
                let e = (pred - obsD[s]) / sigma
                weight[s] = 1 / (1 + e * e)
            }
        }
        lock.lock()
        for img in 0..<n {
            for k in 0..<nodesPerImage {
                let v = Float(min(max(x[img * nodesPerImage + k], -1.0), 1.0))
                for cc in (singleChannel ? [0, 1, 2] : [c]) { result[img][cc * nodesPerImage + k] = v }
            }
        }
        lock.unlock()
    }
    return result
}

// MARK: - 曝光统一的两条原则
//
// ① 以亮部为基准（gaugeToHighlights）：增益场只确定「各张图之间的相对曝光」，整体平移多少是自由的。
//    取亮部（亮度 ≥ 0.45 的像素）增益的 98% 分位数为 1：接近削顶的亮部不被提亮，不推爆原片未过曝的天空；
//    整体明暗在「以最暗为准」与「以最亮为准」之间，较暗的照片仍是暗的、不被凭空提亮到最亮。
//    没有任何逐像素的判据（不判断哪里是灯），所以没有描边、光晕、斑块。
// ② 所有图共用同一条软肩部曲线（shoulder）：增益 > 1 的暗区提亮后超过 knee 的部分不硬截断，而是连续、单调地压向 1。
//    按最大通道压缩、三个通道同比例缩放，色相不变（白灯不会被压成蓝灰，橙色不会偏黄）。
//    同一个线性亮度无论来自哪张图都映射到同一个输出值，重叠处自然一致。
//
// HDR 图：肩部压缩掉的那一份（m / S(m)）记入 HDR/SDR 亮度比，HDR 层仍是肩部之前的真实亮度。

/// 肩部起点（线性亮度）：低于它的像素完全不受曲线影响
let shoulderKnee: Float = 0.8

/// 高光保留（仅曝光复原的压暗）：灯、亮窗、亮墙、LED 楼面这类「亮点」不随整体一起压暗，保持原片亮度。见 README「曝光匹配」。
/// - 逐像素：有效对数增益 = lg · (1 − k(m0) · P)，m0 = 原片最大通道线性亮度，k = clipRamp。过渡跨 3 档，光晕柔和，没有剪纸感的硬边。
/// - P（highlightProtectGrid）：这里是不是「亮点」。两个条件相乘：
///   ① 比背景亮得多：背景 = 开运算后的亮度（窄于约 100 个低分辨率像素的亮物体被抹掉；横向长条开运算让地平线亮带也算背景）；
///   ② 与天空 / 海面不平滑相连：从平滑且接近背景亮度的像素出发扩散，跨过明显的明暗边缘才有代价。
///      地平线晚霞亮带、楼缝里的天空与周围天空平滑相连 → 照常压暗；楼、墙、灯与周围隔着明暗边缘 → 保留，整块区域取同一个值。
/// - 失败过的做法（别再试）：只看亮度（天空斑块）；过曝面积占比（楼顶被压暗、楼周光晕）；逐像素纹理判断（墙面暗斑）；
///   引导滤波扩散纹理（沿天空漏出光晕）；背景比值 + 圆形窗口模糊（地平线上方一条亮带）；iPhone 增益图的 HDR 余量（天空斑块）；
///   过曝一致性（天空方斑、曝光复原被抵消）；在 HDR 空间压暗再色调映射（整体变亮，扣除平均提亮后天空出低频色带）。见 README。
let protectGX = 1024, protectGY = 768
/// 过渡曲线 k（按原片最大通道亮度 m0）：对数域 [clipLo, 1]（过曝前 3 档到过曝）由 0 平滑升到 1。
/// 用原片亮度而不是统一曝光后的亮度：同一盏灯在每张原片里都接近过曝，保留程度一致；
/// 按统一后的亮度算，压得越狠的那张保留越少，灯和红色 LED 发灰。
let clipLo: Float = 0.125
@inline(__always) func clipRamp(_ m0: Float) -> Float {
    let t = min(max(1 - log2f(max(m0, 1e-6)) / log2f(clipLo), 0), 1)
    return t * t * (3 - 2 * t)
}

/// 每张原片一张「可保留」网格（protectGX × protectGY，源图归一化坐标，约每 4 个原片像素一格），值 0…1。
/// 在原片低分辨率图上统计：周围（σ = 长边 / 24）的像素里，「高亮且平滑」的占多少（按 k(m0) 加权）；占比 12% 以下 = 1，35% 以上 = 0。
/// HDR 综合判断开关（见 highlightProtectGrid 末尾）：有增益图时用 HDR 余量辅助判断「光源」
let hdrJudge = true
/// 默认值（界面滑块「反射面亮度」，StitchOptions.surfaceStrength）：非光源（夕阳照亮的墙、屋顶）退回压暗量的比例。仅 HDR 综合判断时生效
let protectNonEmissive: Float = 0.75
/// 默认值（界面滑块「光源亮度」，StitchOptions.lightStrength）：光源（发光面、HDR 判为光源的灯；无增益图时所有保留区）退回压暗量的比例。
/// 1 = 完全退回最亮原片的亮度；曝光复原版（对比图第 2 张）相当于很少退回。用户认为第 2 张的高光亮度更合适，取两者之间
let highlightStrength: Float = 0.8
/// 峰值：光源（发光面、HDR 判为光源的灯）上，最亮原片里接近过曝的点（0.7 → 0.95）额外抬回，最亮处完全退回原片亮度，
/// 灯珠恢复「发亮」的感觉；楼面主体仍按 highlightStrength。被照亮的墙、屋顶不参与。
let peakBoost = true
let peakLo: Float = 0.7, peakHi: Float = 0.95
@inline(__always) func peakRamp(_ y0: Float) -> Float {
    let u = min(max((y0 - peakLo) / (peakHi - peakLo), 0), 1); return u * u * (3 - 2 * u)
}

func highlightProtectGrid(lowRGB: [Float], w: Int, h: Int, ratio: [Float]? = nil,
                          light: Float = highlightStrength, surface: Float = protectNonEmissive) -> [Float] {
    @inline(__always) func ss(_ x: Float, _ a: Float, _ b: Float) -> Float { let u = min(max((x - a) / (b - a), 0), 1); return u * u * (3 - 2 * u) }
    let pl = w * h
    var y = [Float](repeating: 0, count: pl)
    // 用最大通道而不是亮度（luma）：红色 LED 的 luma 只有最大通道的约 1/4，用 luma 会被判成「不够亮」，红色被压暗发浑
    for t in 0..<pl { y[t] = max(lowRGB[t], max(lowRGB[pl + t], lowRGB[2 * pl + t])) }
    // 背景亮度：方窗开运算（窄于窗口的亮物体被抹掉）与横向长条开运算（地平线上的亮带算背景）取大，再模糊
    let R = 50, Lh = 75
    let sq = rankFilter(rankFilter(y, w: w, h: h, rx: R, ry: R, isMin: true), w: w, h: h, rx: R, ry: R, isMin: false)
    let hl = rankFilter(rankFilter(y, w: w, h: h, rx: Lh, ry: 0, isMin: true), w: w, h: h, rx: Lh, ry: 0, isMin: false)
    var bg0 = [Float](repeating: 0, count: pl)
    for t in 0..<pl { bg0[t] = max(sq[t], hl[t]) }
    let bg = gaussianBlur(bg0, w: w, h: h, sigma: Float(R) / 3)
    // 平滑度（σ=1 尺度的相对细节）
    let ys = gaussianBlur(y, w: w, h: h, sigma: 1)
    var d1 = [Float](repeating: 0, count: pl)
    for t in 0..<pl { d1[t] = abs(y[t] - ys[t]) }
    let db1 = gaussianBlur(d1, w: w, h: h, sigma: 1)
    // 连通性：从「接近背景亮度且平滑」的像素（天空、海面）出发沿相邻像素扩散，每一步代价 = 对数亮度跳变超过 τ 的部分。
    // 与天空平滑相连的亮区（地平线亮带、楼缝里的天空）代价 ≈ 0 → 照常压暗；灯、亮楼、亮墙与周围隔着明显的明暗边缘 → 代价高 → 保留
    var lg2 = [Float](repeating: 0, count: pl)
    for t in 0..<pl { lg2[t] = log2f(y[t] + 0.003) }   // 用未模糊的亮度：模糊会把楼的边缘摊成几个小台阶，每步都低于 τ，楼就被当成天空
    let tau: Float = 0.05, seedR: Float = 1.3, seedS: Float = 0.02
    var cost = [Float](repeating: .infinity, count: pl)
    for t in 0..<pl where y[t] < seedR * bg[t] && db1[t] < seedS * max(ys[t], 1e-3) { cost[t] = 0 }
    cost.withUnsafeMutableBufferPointer { cp in
        let c = cp.baseAddress!
        lg2.withUnsafeBufferPointer { lp in
            let L = lp.baseAddress!
            @inline(__always) func relax(_ t: Int, _ u: Int) {
                let v = c[u] + max(abs(L[t] - L[u]) - tau, 0)
                if v < c[t] { c[t] = v }
            }
            for _ in 0..<4 {
                for py in 0..<h { for px in 0..<w {
                    let t = py * w + px
                    if px > 0 { relax(t, t - 1) }
                    if py > 0 { relax(t, t - w); if px > 0 { relax(t, t - w - 1) }; if px < w - 1 { relax(t, t - w + 1) } }
                } }
                for py in stride(from: h - 1, through: 0, by: -1) { for px in stride(from: w - 1, through: 0, by: -1) {
                    let t = py * w + px
                    if px < w - 1 { relax(t, t + 1) }
                    if py < h - 1 { relax(t, t + w); if px < w - 1 { relax(t, t + w + 1) }; if px > 0 { relax(t, t + w - 1) } }
                } }
            }
        }
    }
    let g0: Float = 1.8, g1: Float = 3.5, c0: Float = 0.3, c1: Float = 0.6
    var gate = [Float](repeating: 0, count: pl)
    // 发光面（LED 楼面、灯箱、亮窗成片）：按「区域」判断，而不是逐像素。
    // 逐像素的「比背景亮」在 LED 面上点亮的灯珠是 1、灯珠之间的缝是 0，抬升量逐像素跳变 → 楼面发脏；红色 LED 的最大通道多在 0.8 左右，也不算过曝。
    // 区域亮度 Ym = 与天空隔开的像素（obj）在 σ≈长边/200 邻域里的平均亮度；Ym 比背景亮 1.4～2.2 倍且本身接近过曝（0.4～0.65）→ 整面按同一比例抬升。
    var obj = [Float](repeating: 0, count: pl), yo = [Float](repeating: 0, count: pl)
    for t in 0..<pl { let o = ss(cost[t], c0, c1); obj[t] = o; yo[t] = o * y[t] }
    let es = Float(max(w, h)) / 200
    let bo = gaussianBlur(obj, w: w, h: h, sigma: es), byo = gaussianBlur(yo, w: w, h: h, sigma: es)
    // HDR 综合判断：iPhone 增益图的 HDR 余量（log2 HDR/SDR）大致是 SDR 亮度的一条色调曲线（天空 0.4 → 0.46，0.9 → 0.66），
    // 不能直接当判据（明亮天空的余量比夕阳照亮的墙还大）；也不能和周围比（房子周围是暗树，余量低，房子反而显得「高出」）。
    // 用「比同亮度的天空 / 海面高出多少」：每张图用背景像素（与天空平滑相连的，obj < 0.5）拟合 亮度 → 余量 曲线 r̂(y)，
    // 光源（LED 楼面 +0.1～+0.26、灯）高于曲线；墙、屋顶低于曲线（−0.1～−0.2）。逐像素超出量 → 灯；区域平均超出量 → 发光面
    var lsrc = [Float](repeating: 1, count: pl), eh = [Float](repeating: 1, count: pl)
    let useHDR = hdrJudge && ratio != nil && ratio!.count == pl
    if useHDR, let ratio {
        let rs = gaussianBlur(ratio, w: w, h: h, sigma: 1)
        let nb = 32
        var sum = [Float](repeating: 0, count: nb), cnt = [Float](repeating: 0, count: nb)
        for t in 0..<pl where obj[t] < 0.5 { let k = min(Int(y[t] * Float(nb)), nb - 1); sum[k] += rs[t]; cnt[k] += 1 }
        var curve = [Float](repeating: .nan, count: nb)
        for k in 0..<nb where cnt[k] >= 30 { curve[k] = sum[k] / cnt[k] }
        if let first = curve.firstIndex(where: { !$0.isNaN }), let last = curve.lastIndex(where: { !$0.isNaN }) {
            for k in 0..<first { curve[k] = curve[first] }
            for k in (last + 1)..<nb { curve[k] = curve[last] }   // 比天空更亮的地方没有背景参照，按最亮一档外推（偏向判为光源）
            var k = first
            while k < last {
                var j = k + 1; while curve[j].isNaN { j += 1 }
                for m in (k + 1)..<j { curve[m] = curve[k] + (curve[j] - curve[k]) * Float(m - k) / Float(j - k) }
                k = j
            }
            for k in 1..<nb { curve[k] = max(curve[k], curve[k - 1]) }   // 色调曲线单调
            var res = [Float](repeating: 0, count: pl), ro = [Float](repeating: 0, count: pl)
            for t in 0..<pl {
                let fy = min(max(y[t] * Float(nb) - 0.5, 0), Float(nb - 1)); let k0 = min(Int(fy), nb - 2), u = fy - Float(k0)
                res[t] = rs[t] - (curve[k0] * (1 - u) + curve[k0 + 1] * u)
                ro[t] = obj[t] * res[t]
            }
            let bro = gaussianBlur(ro, w: w, h: h, sigma: es)
            for t in 0..<pl {
                lsrc[t] = ss(res[t], 0, 0.15)
                eh[t] = ss(bro[t] / max(bo[t], 1e-3), -0.05, 0.1)
            }
        }
    }
    var gn = [Float](repeating: 0, count: pl), gq = [Float](repeating: 0, count: pl)
    for t in 0..<pl {
        let r = y[t] / max(bg[t], 1e-3)
        let ym = byo[t] / max(bo[t], 1e-3)
        // 区域本身要接近过曝（0.4～0.65）：发光的 LED 面区域亮度 0.6～0.9；夕阳照亮的墙和红屋顶只有 0.3～0.45，
        // 按 clipRamp(Ym)（从 0.125 起）会被当成发光面整面抬亮，屋顶比周围草地还亮，显假（第 2 组海堤边的红顶房子）
        // 有 HDR 时：区域亮度与区域 HDR 余量两条证据取几何平均（两者都要有），亮度门槛放宽到 0.35
        let lum = useHDR ? (ss(ym, 0.35, 0.65) * eh[t]).squareRoot() : ss(ym, 0.4, 0.65)
        let e = ss(ym / max(bg[t], 1e-3), 1.4, 2.2) * ss(bo[t], 0.3, 0.6) * lum
        // 两个平面：发光面量（整面抬回最亮原片，不走逐像素过渡曲线）、非发光面量（按 k 抬回各张平均；HDR 判为非光源的只退回一部分）
        let pe = e * ss(r, 0.5, 0.9) * obj[t]
        let pp = max(ss(r, g0, g1) * obj[t], pe)
        let a: Float = useHDR ? surface + (light - surface) * lsrc[t] : light
        gate[t] = pe * light
        gn[t] = (pp - pe) * a
        // 峰值资格：发光面，或 HDR 判为光源的像素（无增益图时分不出，按都是光源）
        gq[t] = peakBoost ? (useHDR ? max(e, lsrc[t]) : 1) : 0
    }
    let gp = protectGX * protectGY
    var g = [Float](repeating: 0, count: 3 * gp)
    for gy in 0..<protectGY { for gx in 0..<protectGX {
        let x = min(Int(Float(gx) / Float(protectGX - 1) * Float(w - 1) + 0.5), w - 1)
        let yy = min(Int(Float(gy) / Float(protectGY - 1) * Float(h - 1) + 0.5), h - 1)
        g[gy * protectGX + gx] = gate[yy * w + x]
        g[gp + gy * protectGX + gx] = gn[yy * w + x]
        g[2 * gp + gy * protectGX + gx] = gq[yy * w + x]
    } }
    return g
}

/// 局部最小 / 最大（van Herk / Gil-Werman，每像素 O(1)），rx、ry 为横向、纵向半径（0 = 该方向不滤波）
func rankFilter(_ a: [Float], w: Int, h: Int, rx: Int, ry: Int, isMin: Bool) -> [Float] {
    let n = w * h
    let buf = UnsafeMutablePointer<Float>.allocate(capacity: n), tmp = UnsafeMutablePointer<Float>.allocate(capacity: n)
    defer { buf.deallocate(); tmp.deallocate() }
    a.withUnsafeBufferPointer { buf.initialize(from: $0.baseAddress!, count: n) }
    func line(_ p: UnsafeMutablePointer<Float>, _ len: Int, _ st: Int, _ r: Int, _ out: UnsafeMutablePointer<Float>) {
        let k = 2 * r + 1, m = len + 2 * r
        let pad = UnsafeMutablePointer<Float>.allocate(capacity: 3 * m)
        defer { pad.deallocate() }
        let g = pad + m, hh = pad + 2 * m
        let fill: Float = isMin ? .infinity : -.infinity
        for i in 0..<m { let j = i - r; pad[i] = (j >= 0 && j < len) ? p[j * st] : fill }
        for i in 0..<m { g[i] = i % k == 0 ? pad[i] : (isMin ? min(g[i - 1], pad[i]) : max(g[i - 1], pad[i])) }
        var i = m - 1
        while i >= 0 { hh[i] = (i == m - 1 || (i + 1) % k == 0) ? pad[i] : (isMin ? min(hh[i + 1], pad[i]) : max(hh[i + 1], pad[i])); i -= 1 }
        for j in 0..<len { out[j * st] = isMin ? min(hh[j], g[j + 2 * r]) : max(hh[j], g[j + 2 * r]) }
    }
    if rx > 0 { parallelFor(h) { y in line(buf + y * w, w, 1, rx, tmp + y * w) } } else { tmp.update(from: buf, count: n) }
    if ry > 0 { parallelFor(w) { x in line(tmp + x, h, w, ry, buf + x) } } else { buf.update(from: tmp, count: n) }
    return Array(UnsafeBufferPointer(start: buf, count: n))
}

@inline(__always) func protectAt(_ g: [Float], u: Float, v: Float, plane: Int = 0) -> Float {
    let fx = min(max(u, 0), 1) * Float(protectGX - 1), fy = min(max(v, 0), 1) * Float(protectGY - 1)
    let x0 = min(Int(fx), protectGX - 2), y0 = min(Int(fy), protectGY - 2)
    let tx = fx - Float(x0), ty = fy - Float(y0), b = plane * protectGX * protectGY + y0 * protectGX + x0
    return (g[b] * (1 - tx) + g[b + 1] * tx) * (1 - ty) + (g[b + protectGX] * (1 - tx) + g[b + protectGX + 1] * tx) * ty
}



/// 按增益范围的肩部：可能出现的最大亮度为 R（R = 覆盖此处各张的最大增益，原片过曝 1 × R）。
/// m ≤ knee 恒等；之后 f(m) = knee + (m − knee) / (1 + a·(m − knee))，a 使 f(R) = 1。斜率在 knee 处为 1（C1 连续）。
/// R ≤ 1（此处没有任何一张被提亮）时 a = 0，完全不压缩：原片里接近过曝的云层细节（第 9 组右上角）原样保留。
/// 旧的固定肩部不管增益多少都把 0.8 以上压缩到斜率 0.37，锁定曝光的组（增益≈1）也被压，云的层次被抹平。
@inline(__always) func rangeShoulder(_ m: Float, logR: Float) -> Float {
    if m <= shoulderKnee { return m }
    let R = expf(min(max(logR, 0), 4.0))
    let a = (R - 1) / ((1 - shoulderKnee) * max(R - shoulderKnee, 1e-3))
    return shoulderKnee + (m - shoulderKnee) / (1 + a * (m - shoulderKnee))
}

/// 软肩部：m ≤ knee 时恒等；之后以 C1 连续（斜率为 1）的指数曲线趋近 1。m 为统一曝光后的最大通道线性亮度。
@inline(__always) func shoulder(_ m: Float) -> Float {
    if m <= shoulderKnee { return m }
    let r = 1 - shoulderKnee
    return shoulderKnee + r * (1 - expf(-(m - shoulderKnee) / r))
}

/// 以亮部为基准整体平移增益场（见上）。各通道平移量相同，色彩与图间一致性都不变。返回平移的线性倍率（<1 = 整体压暗）。
func gaugeToHighlights(_ fields: inout [[Float]], vals: [[Float]], uv: [[Float]], plane: Int, strength: Float = 1) -> Float {
    // 亮部（亮度 ≥ 0.45 的像素）增益对数的 98% 分位数平移为 0：接近削顶的亮部增益不超过 1（不被提亮，不推爆原片未过曝的天空），
    // 其余整体向亮部看齐，所以整体比「以最暗为准」亮、比「以最亮为准」暗。只压不提；各通道平移量相同，色彩与图间一致性不变。
    var logs: [Float] = []
    for i in 0..<fields.count where !fields[i].isEmpty {
        for t in 0..<plane {
            let r = vals[i][t], g = vals[i][plane + t], b = vals[i][2 * plane + t]
            guard r >= 0 else { continue }
            if lumaR * r + lumaG * g + lumaB * b < 0.45 { continue }
            let gn = logGainAt(fields[i], u: uv[i][2 * t], v: uv[i][2 * t + 1])
            logs.append(lumaR * gn.x + lumaG * gn.y + lumaB * gn.z)
        }
    }
    guard logs.count >= 50 else { return 1 }
    logs.sort()
    // strength：按原片 EXIF 里各张曝光量的差异缩放（曝光锁定的一组 = 0，不压暗；自动曝光差异大 = 1）
    let shift = logs[Int(Float(logs.count - 1) * 0.98)] * strength
    guard shift > 0 else { return 1 }
    for i in 0..<fields.count { for k in 0..<fields[i].count { fields[i][k] -= shift } }
    return expf(-shift)
}

// MARK: - 默认算法（曝光复原关闭时）：保留原片大尺度明暗走势 + 高光锚定

/// 大尺度保留原片的明暗走势。
///
/// solveGainFields 把所有照片统一到同一曝光：逆光拍的一侧手机自动曝光调亮了，统一后会被整体压暗好几档
/// （例如日落全景背向太阳的一侧）。这里把已施加的增益在画布上取平均、做很大尺度的平滑，
/// 再按 strength 比例退回去：F(x) = E(x)^(-strength)。F 只随画布位置缓慢变化，同一位置所有照片乘同一个值，
/// 重叠处依然一致、不会出现接缝；只是整幅画面的大尺度明暗被压缩。各张曝光本来就一致时 E 近似常数，
/// 随后的高光锚定会把它抵消，结果不变。
/// - canvasPos(i, u, v)：第 i 张源图归一化坐标在低分辨率画布上的位置
/// - 返回：画布上退回的最大与最小倍率之比（用于日志）
func relaxExposure(_ fields: inout [[Float]], vals: [[Float]], uv: [[Float]], w: Int, h: Int, strength: Float,
                   canvasPos: (Int, Float, Float) -> (Float, Float)?) -> Float {
    let plane = w * h
    // 1. 每个画布位置已施加的亮度增益（对数，各图平均）
    var sum = [Float](repeating: 0, count: plane), cnt = [Float](repeating: 0, count: plane)
    for i in 0..<fields.count where !fields[i].isEmpty {
        for t in 0..<plane where vals[i][t] >= 0 {
            let g = gainAt(fields[i], u: uv[i][2 * t], v: uv[i][2 * t + 1])
            sum[t] += log(lumaR * g.x + lumaG * g.y + lumaB * g.z); cnt[t] += 1
        }
    }
    // 2. 归一化卷积做大尺度平滑（无图处由周围外推）
    let sigma = Float(max(w, h)) / 16
    let bs = gaussianBlur(sum, w: w, h: h, sigma: sigma), bc = gaussianBlur(cnt, w: w, h: h, sigma: sigma)
    var logE = [Float](repeating: 0, count: plane)
    for t in 0..<plane { logE[t] = bc[t] > 1e-4 ? bs[t] / bc[t] : 0 }
    func sample(_ x: Float, _ y: Float) -> Float {
        let xc = min(max(x, 0), Float(w - 1)), yc = min(max(y, 0), Float(h - 1))
        let x0 = min(Int(xc), max(w - 2, 0)), y0 = min(Int(yc), max(h - 2, 0))
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        let fx = xc - Float(x0), fy = yc - Float(y0)
        return (logE[y0 * w + x0] * (1 - fx) + logE[y0 * w + x1] * fx) * (1 - fy) + (logE[y1 * w + x0] * (1 - fx) + logE[y1 * w + x1] * fx) * fy
    }
    // 3. 把 -strength·logE 加到各图的增益节点上（节点间双线性，F 足够平滑）
    var lo = Float.infinity, hi = -Float.infinity
    for i in 0..<fields.count where !fields[i].isEmpty {
        for gy in 0..<gainGridY { for gx in 0..<gainGridX {
            guard let (x, y) = canvasPos(i, Float(gx) / Float(gainGridX - 1), Float(gy) / Float(gainGridY - 1)) else { continue }
            let d = -strength * sample(x, y)
            lo = min(lo, d); hi = max(hi, d)
            for c in 0..<3 { fields[i][c * nodesPerImage + gy * gainGridX + gx] += d }
        } }
    }
    return hi >= lo ? expf(hi - lo) : 1
}

/// 曝光复原：按 EXIF 补足大尺度的曝光走势。
/// 增益场由重叠区求得，但手机的色调映射会压缩重叠区的亮度差，自动曝光的差异只能还原一部分（第 13 组 EXIF 差 1.9 档，只还原约 1 档）。
/// 每个画布位置：目标对数增益 = −各张 EXIF 曝光量（ln）的平均，减去已施加的对数增益的平均 = 残差；大尺度平滑、去均值后按 alpha 加回。
/// 同一位置所有照片乘同一个值，重叠处依然一致。
func exifTrend(_ fields: inout [[Float]], vals: [[Float]], uv: [[Float]], w: Int, h: Int, stops: [Double], alpha: Float,
               canvasPos: (Int, Float, Float) -> (Float, Float)?) -> Float {
    let plane = w * h
    var sum = [Float](repeating: 0, count: plane), cnt = [Float](repeating: 0, count: plane)
    for i in 0..<fields.count where !fields[i].isEmpty {
        let target = -Float(stops[i]) * logf(2)
        for t in 0..<plane where vals[i][t] >= 0 {
            let g = logGainAt(fields[i], u: uv[i][2 * t], v: uv[i][2 * t + 1])
            sum[t] += target - (lumaR * g.x + lumaG * g.y + lumaB * g.z); cnt[t] += 1
        }
    }
    let sigma = Float(max(w, h)) / 16
    let bs = gaussianBlur(sum, w: w, h: h, sigma: sigma), bc = gaussianBlur(cnt, w: w, h: h, sigma: sigma)
    var r = [Float](repeating: 0, count: plane)
    var mean: Double = 0, mc: Double = 0
    for t in 0..<plane { r[t] = bc[t] > 1e-4 ? bs[t] / bc[t] : 0; if cnt[t] > 0 { mean += Double(r[t]); mc += 1 } }
    let m = Float(mean / max(mc, 1))
    func sample(_ x: Float, _ y: Float) -> Float {
        let xc = min(max(x, 0), Float(w - 1)), yc = min(max(y, 0), Float(h - 1))
        let x0 = min(Int(xc), max(w - 2, 0)), y0 = min(Int(yc), max(h - 2, 0))
        let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
        let fx = xc - Float(x0), fy = yc - Float(y0)
        return (r[y0 * w + x0] * (1 - fx) + r[y0 * w + x1] * fx) * (1 - fy) + (r[y1 * w + x0] * (1 - fx) + r[y1 * w + x1] * fx) * fy
    }
    // 上限：画布上最多补 0.5 档。第 1、2 组 EXIF 差 3 档以上，不设上限会补到 1.2–1.4 档，整体压过头；
    // 第 12 组只需 0.5 档，第 13 组 0.5 档时已接近第 14 组
    var rlo = Float.infinity, rhi = -Float.infinity
    for t in 0..<plane where cnt[t] > 0 { rlo = min(rlo, r[t]); rhi = max(rhi, r[t]) }
    let cap = 0.5 * logf(2)
    let capScale: Float = rhi > rlo && alpha * (rhi - rlo) > cap ? cap / (alpha * (rhi - rlo)) : 1
    var lo = Float.infinity, hi = -Float.infinity
    for i in 0..<fields.count where !fields[i].isEmpty {
        for gy in 0..<gainGridY { for gx in 0..<gainGridX {
            guard let (x, y) = canvasPos(i, Float(gx) / Float(gainGridX - 1), Float(gy) / Float(gainGridY - 1)) else { continue }
            let d = alpha * (sample(x, y) - m) * capScale
            lo = min(lo, d); hi = max(hi, d)
            for c in 0..<3 { fields[i][c * nodesPerImage + gy * gainGridX + gx] += d }
        } }
    }
    return hi >= lo ? (hi - lo) / logf(2) : 0
}

/// 以高光为基准整体平移增益场：亮部（接近剪切）的增益不超过 1，避免把原片未过曝的天空推爆。
/// 各通道平移量相同，色彩与图间一致性都不变。返回平移后的线性倍率。
func anchorHighlights(_ fields: inout [[Float]], vals: [[Float]], uv: [[Float]], plane: Int, strength: Float = 1) -> Float {
    var logs: [Float] = []
    for i in 0..<fields.count where !fields[i].isEmpty {
        for t in 0..<plane {
            let r = vals[i][t], g = vals[i][plane + t], b = vals[i][2 * plane + t]
            guard r >= 0 else { continue }
            let y = lumaR * r + lumaG * g + lumaB * b
            if y < 0.45 { continue }
            let gn = gainAt(fields[i], u: uv[i][2 * t], v: uv[i][2 * t + 1])
            logs.append(log(lumaR * gn.x + lumaG * gn.y + lumaB * gn.z))
        }
    }
    guard logs.count >= 50 else { return 1 }
    logs.sort()
    let shift = logs[Int(Float(logs.count - 1) * 0.98)] * strength
    guard shift > 0 else { return 1 }
    for i in 0..<fields.count { for k in 0..<fields[i].count { fields[i][k] -= shift } }
    return expf(-shift)
}

