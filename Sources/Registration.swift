import Foundation
import simd

/// 一对图像间的对应点（全分辨率像素坐标）
struct PairMatches {
    let i: Int, j: Int
    var pi: [Vec2]
    var pj: [Vec2]
}

/// 全分辨率灰度（16 位存储以节省内存）
struct Gray16 {
    let w: Int, h: Int
    var px: [UInt16]
}

// MARK: - RANSAC 估计相对旋转

/// 固定种子的随机数（SplitMix64）：同样的输入每次得到完全相同的拼接结果
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 返回 (Q, 内点索引)，Q 满足 rayB ≈ Q · rayA
func ransacRotation(camA: Camera, camB: Camera, pa: [Vec2], pb: [Vec2], threshold: Double, iterations: Int = 1500) -> (Mat3, [Int])? {
    let n = pa.count
    if n < 6 { return nil }
    let ra = pa.map { camA.ray($0) }, rb = pb.map { camB.ray($0) }

    func inliers(_ Q: Mat3) -> [Int] {
        var out: [Int] = []
        for k in 0..<n {
            guard let p = camB.projectCam(Q * ra[k]) else { continue }
            if simd_length_squared(p - pb[k]) < threshold * threshold { out.append(k) }
        }
        return out
    }

    var rng = SeededRNG(state: UInt64(n) &* 2654435761)
    var best: [Int] = []
    for _ in 0..<iterations {
        let a = Int.random(in: 0..<n, using: &rng)
        var b = Int.random(in: 0..<n, using: &rng)
        if a == b { b = (b + 1) % n }
        if simd_dot(ra[a], ra[b]) > 0.9998 { continue }
        let Q = hornRotation([ra[a], ra[b]], [rb[a], rb[b]])
        let inl = inliers(Q)
        if inl.count > best.count { best = inl }
    }
    if best.count < 6 { return nil }
    var Q = hornRotation(best.map { ra[$0] }, best.map { rb[$0] })
    for _ in 0..<3 {
        let inl = inliers(Q)
        if inl.count < 6 { break }
        best = inl
        Q = hornRotation(best.map { ra[$0] }, best.map { rb[$0] })
    }
    return (Q, best)
}

// MARK: - 光束法平差（旋转 + 分组焦距 + 视差）

struct BundleResult { var rms: Double; var iterations: Int }

/// 最小化双向重投影误差（Huber 鲁棒核，Levenberg–Marquardt）
///
/// 视差模型：手持绕身体转动时镜头并不在转轴上，而是在转轴前方约一臂远处。设镜头相对转轴的偏移在相机坐标中
/// 为固定向量 O = (ox, oy, 1)（尺度任意），第 i 张的光心即 R_i·O。每个对应点再有一个逆深度 ρ ≥ 0
/// （0 = 无穷远），按闭式解逐点求出，不作为全局参数。这样远景（海平面、远山）的 ρ≈0，单独决定旋转；
/// 近处树木用 ρ>0 吸收视差，不再把相机“拧”出横滚。没有视差（三脚架、全景云台）时 ρ 全为 0，
/// O 受弱先验约束停在 0 附近，结果与纯旋转模型相同。
/// - offset: 输入初值、输出估计的 (ox, oy)；传 nil 表示使用纯旋转模型
func bundleAdjust(cams: inout [Camera], focalGroup: [Int], focalPrior: [Double], root: Int,
                  pairs: [PairMatches], huber: Double, offset: UnsafeMutablePointer<Vec2>? = nil,
                  maxIter: Int = 60, trimRounds: Int = 0) -> BundleResult {
    let n = cams.count
    let nGroups = (focalGroup.max() ?? 0) + 1
    // 参数布局：每个非根图像 3 个旋转参数，之后每个焦距分组 1 个 log f 参数，最后（可选）2 个镜头偏移参数
    var rotIndex = [Int](repeating: -1, count: n)
    var np = 0
    for i in 0..<n where i != root { rotIndex[i] = np; np += 3 }
    let focalBase = np
    np += nGroups
    let useParallax = offset != nil
    // ρ 的岭项：逐点自由的 ρ 与旋转幅度存在退化——所有旋转同比缩小、所有点取同一 ρ>0 时残差不变，
    // 结果整幅画面被横向压窄、焦距偏大（楼会变瘦）。加一点 ρ² 代价即可消除退化；
    // 但它太大时近景（树）残留的视差又会把旋转拉偏、海平面错开，0.02 在两者间取得平衡。
    let ridgeC = 0.02
    let offBase = np
    if useParallax { np += 2 }
    var off = offset?.pointee ?? Vec2(0, 0)

    struct Obs { let i: Int, j: Int, pi: Vec2, pj: Vec2 }
    var obs: [Obs] = []
    for p in pairs { for k in 0..<p.pi.count { obs.append(Obs(i: p.i, j: p.j, pi: p.pi[k], pj: p.pj[k])) } }
    if obs.isEmpty { return BundleResult(rms: 0, iterations: 0) }

    /// 给定逆深度 ρ 的双向残差
    @inline(__always) func residualAt(_ Ri: Mat3, _ fi: Double, _ Rj: Mat3, _ fj: Double, _ base: Vec3,
                                      _ di: Vec3, _ dj: Vec3, _ rho: Double, _ o: Obs) -> SIMD4<Double>? {
        let ci = cams[o.i], cj = cams[o.j]
        let a = Rj.transpose * (di + rho * base)
        let b = Ri.transpose * (dj - rho * base)
        guard a.z > 1e-6, b.z > 1e-6 else { return nil }
        return SIMD4(fj * a.x / a.z + cj.cx - o.pj.x, fj * a.y / a.z + cj.cy - o.pj.y,
                     fi * b.x / b.z + ci.cx - o.pi.x, fi * b.y / b.z + ci.cy - o.pi.y)
    }
    func residual(_ Ri: Mat3, _ fi: Double, _ Rj: Mat3, _ fj: Double, _ off: Vec2, _ o: Obs) -> SIMD4<Double>? {
        let ci = cams[o.i], cj = cams[o.j]
        let di = Ri * simd_normalize(Vec3((o.pi.x - ci.cx) / fi, (o.pi.y - ci.cy) / fi, 1))
        let dj = Rj * simd_normalize(Vec3((o.pj.x - cj.cx) / fj, (o.pj.y - cj.cy) / fj, 1))
        guard let r0 = residualAt(Ri, fi, Rj, fj, .zero, di, dj, 0, o) else { return nil }
        if !useParallax { return r0 }
        // 光心之差 c_i − c_j = (R_i − R_j)·O；逆深度 ρ 取线性化最小二乘解并限制在 [0, 0.5]
        let O = Vec3(off.x, off.y, 1)
        let base = Ri * O - Rj * O
        let h = 1e-3
        guard let rh = residualAt(Ri, fi, Rj, fj, base, di, dj, h, o) else { return r0 }
        let J = (rh - r0) / h
        let jj = simd_dot(J, J)
        if jj < 1e-12 { return r0 }
        let rho = min(0.5, max(0, -simd_dot(J, r0) / (jj * (1 + ridgeC))))
        if rho == 0 { return r0 }
        return residualAt(Ri, fi, Rj, fj, base, di, dj, rho, o) ?? r0
    }
    func huberCost(_ e2: Double) -> Double {
        let e = sqrt(e2)
        return e <= huber ? e2 : 2 * huber * e - huber * huber
    }
    let priorSigma = 0.05   // 焦距先验（log 空间）：EXIF 等效焦距通常只差几个百分点；15% 太松，特征一多焦距会被带偏近 10%
    let priorWeight = Double(obs.count) * 0.01
    let offPrior = Double(obs.count) * 1e-3   // 镜头偏移的弱先验：无视差时让它停在 0 附近

    func totalCost(_ cs: [Camera], _ off: Vec2) -> Double {
        var c = 0.0
        for o in obs {
            guard let r = residual(cs[o.i].R, cs[o.i].f, cs[o.j].R, cs[o.j].f, off, o) else { c += huberCost(1e6); continue }
            c += huberCost(r.x * r.x + r.y * r.y) + huberCost(r.z * r.z + r.w * r.w)
        }
        for g in 0..<nGroups {
            if let i = (0..<n).first(where: { focalGroup[$0] == g }) {
                let d = (log(cs[i].f) - log(focalPrior[g])) / priorSigma
                c += priorWeight * d * d
            }
        }
        if useParallax { c += offPrior * simd_length_squared(off) }
        return c
    }

    var lambda = 1e-3
    var cost = totalCost(cams, off)
    var iter = 0
    let epsR = 1e-6, epsF = 1e-6, epsO = 1e-4
    func runLM(_ limit: Int) {
    var it0 = 0
    while it0 < limit {
        it0 += 1; iter += 1
        var H = [Double](repeating: 0, count: np * np)
        var g = [Double](repeating: 0, count: np)

        for o in obs {
            let Ri = cams[o.i].R, Rj = cams[o.j].R, fi = cams[o.i].f, fj = cams[o.j].f
            guard let r0 = residual(Ri, fi, Rj, fj, off, o) else { continue }
            var idx: [Int] = []
            var cols: [SIMD4<Double>] = []
            if rotIndex[o.i] >= 0 {
                for k in 0..<3 {
                    var d = Vec3(0, 0, 0); d[k] = epsR
                    if let r = residual(expRot(d) * Ri, fi, Rj, fj, off, o) { idx.append(rotIndex[o.i] + k); cols.append((r - r0) / epsR) }
                }
            }
            if rotIndex[o.j] >= 0 {
                for k in 0..<3 {
                    var d = Vec3(0, 0, 0); d[k] = epsR
                    if let r = residual(Ri, fi, expRot(d) * Rj, fj, off, o) { idx.append(rotIndex[o.j] + k); cols.append((r - r0) / epsR) }
                }
            }
            let gi = focalGroup[o.i], gj = focalGroup[o.j]
            let s = exp(epsF)
            if gi == gj {
                if let r = residual(Ri, fi * s, Rj, fj * s, off, o) { idx.append(focalBase + gi); cols.append((r - r0) / epsF) }
            } else {
                if let r = residual(Ri, fi * s, Rj, fj, off, o) { idx.append(focalBase + gi); cols.append((r - r0) / epsF) }
                if let r = residual(Ri, fi, Rj, fj * s, off, o) { idx.append(focalBase + gj); cols.append((r - r0) / epsF) }
            }
            if useParallax {
                for k in 0..<2 {
                    var d = Vec2(0, 0); d[k] = epsO
                    if let r = residual(Ri, fi, Rj, fj, off + d, o) { idx.append(offBase + k); cols.append((r - r0) / epsO) }
                }
            }
            // IRLS 的 Huber 权重（两个方向分别计算）
            let e1 = sqrt(r0.x * r0.x + r0.y * r0.y), e2 = sqrt(r0.z * r0.z + r0.w * r0.w)
            let w1 = e1 <= huber ? 1 : huber / e1, w2 = e2 <= huber ? 1 : huber / e2
            let wv = SIMD4(w1, w1, w2, w2)
            for a in 0..<idx.count {
                let ja = cols[a] * wv
                g[idx[a]] += simd_dot(ja, r0)
                for b in a..<idx.count {
                    let v = simd_dot(ja, cols[b])
                    H[idx[a] * np + idx[b]] += v
                    if a != b { H[idx[b] * np + idx[a]] += v }
                }
            }
        }
        for gIdx in 0..<nGroups {
            if let i = (0..<n).first(where: { focalGroup[$0] == gIdx }) {
                let d = (log(cams[i].f) - log(focalPrior[gIdx])) / priorSigma
                let p = focalBase + gIdx
                H[p * np + p] += priorWeight / (priorSigma * priorSigma)
                g[p] += priorWeight * d / priorSigma
            }
        }
        if useParallax {
            for k in 0..<2 {
                let p = offBase + k
                H[p * np + p] += offPrior
                g[p] += offPrior * off[k]
            }
        }

        var improved = false
        for _ in 0..<10 {
            var A = H
            for d in 0..<np { A[d * np + d] += lambda * max(H[d * np + d], 1e-9) + 1e-12 }
            guard let delta = solveLinear(A, g.map { -$0 }, n: np) else { lambda *= 10; continue }
            var trial = cams
            for i in 0..<n where rotIndex[i] >= 0 {
                let b = rotIndex[i]
                trial[i].R = expRot(Vec3(delta[b], delta[b + 1], delta[b + 2])) * trial[i].R
            }
            for i in 0..<n { trial[i].f *= exp(delta[focalBase + focalGroup[i]]) }
            let trialOff = useParallax ? off + Vec2(delta[offBase], delta[offBase + 1]) : off
            let c = totalCost(trial, trialOff)
            if c < cost {
                let rel = (cost - c) / max(cost, 1e-12)
                cams = trial; off = trialOff; cost = c
                lambda = max(lambda / 3, 1e-9)
                improved = true
                if rel < 1e-7 { it0 = limit }
                break
            }
            lambda *= 4
        }
        if !improved { break }
    }
    }
    runLM(maxIter)
    // 剔除再求解（默认关闭：trimRounds = 0）。实测对云多的素材有害——把有轻微视差、或随风移动的真实点也一起删掉，
    // 焦距被拉低约 1%，云被压窄、山上的细节错位；水面多的素材（P1035790）里它能把残差降下来，但代价更大。
    // 水波、船、灯光这类会动的点只被 Huber 降权，仍会拉偏结果；开启时按当前解的残差用稳健尺度（1.4826·MAD）去掉离群点，再解一遍
    // 剔除再求解：水面波纹、船、灯光这类会动的点只被 Huber 降权，仍会拉偏结果；
    // 先按当前解的残差用稳健尺度（1.4826·MAD）把离群点去掉，再解一遍
    for _ in 0..<trimRounds {
        var es: [Double] = []
        for o in obs {
            guard let r = residual(cams[o.i].R, cams[o.i].f, cams[o.j].R, cams[o.j].f, off, o) else { es.append(1e9); continue }
            es.append(max(sqrt(r.x * r.x + r.y * r.y), sqrt(r.z * r.z + r.w * r.w)))
        }
        let sorted = es.sorted()
        let med = sorted[sorted.count / 2]
        let cut = max(1.0, 3.0 * 1.4826 * med)
        let kept = zip(obs, es).filter { $0.1 <= cut }.map { $0.0 }
        if kept.count == obs.count || kept.count < obs.count / 2 { break }
        obs = kept
        lambda = 1e-3; cost = totalCost(cams, off)
        runLM(maxIter)
    }

    // 正交化，防止数值漂移
    for i in 0..<n {
        let q = simd_quatd(cams[i].R)
        cams[i].R = Mat3(simd_normalize(q))
    }
    offset?.pointee = off
    var se = 0.0, cnt = 0
    for o in obs {
        if let r = residual(cams[o.i].R, cams[o.i].f, cams[o.j].R, cams[o.j].f, off, o) {
            se += simd_length_squared(r); cnt += 2
        }
    }
    return BundleResult(rms: cnt > 0 ? sqrt(se / Double(cnt)) : 0, iterations: iter)
}

// MARK: - 全分辨率亚像素精化（基于全局模型的 Lucas–Kanade）

/// 以当前旋转模型预测 B 中对应的局部透视形变，只求解剩余平移，得到亚像素级对应点。
func refineCorrespondence(A: Gray16, B: Gray16, camA: Camera, camB: Camera, pA: Vec2,
                          radius r: Int = 10, maxShift: Double = 6, minNCC: Float = 0.88) -> Vec2? {
    let M = camB.R.transpose * camA.R
    let side = 2 * r + 1, n = side * side
    var T = [Float](repeating: 0, count: n)
    var base = [Vec2](repeating: .zero, count: n)
    return A.px.withUnsafeBufferPointer { ap -> Vec2? in
        B.px.withUnsafeBufferPointer { bp -> Vec2? in
            let a = ap.baseAddress!, b = bp.baseAddress!
            var k = 0
            for dy in -r...r {
                for dx in -r...r {
                    let q = Vec2(pA.x + Double(dx), pA.y + Double(dy))
                    guard camA.contains(q, margin: 1), let pb = camB.projectCam(M * camA.ray(q)),
                          camB.contains(pb, margin: maxShift + 2) else { return nil }
                    T[k] = sampleBilinear16(a, A.w, A.h, q.x, q.y)
                    base[k] = pb
                    k += 1
                }
            }
            // 纹理检查：结构张量最小特征值
            var sxx: Float = 0, syy: Float = 0, sxy: Float = 0
            for y in 1..<(side - 1) {
                for x in 1..<(side - 1) {
                    let gx = (T[y * side + x + 1] - T[y * side + x - 1]) * 0.5
                    let gy = (T[(y + 1) * side + x] - T[(y - 1) * side + x]) * 0.5
                    sxx += gx * gx; syy += gy * gy; sxy += gx * gy
                }
            }
            let cnt = Float((side - 2) * (side - 2))
            let tr = (sxx + syy) / (2 * cnt), dd = (sxx - syy) / (2 * cnt)
            let minEig = tr - sqrtf(dd * dd + (sxy / cnt) * (sxy / cnt))
            if minEig < 4e-6 { return nil }

            var mT: Float = 0
            for v in T { mT += v }
            mT /= Float(n)
            var vT: Float = 0
            for v in T { vT += (v - mT) * (v - mT) }
            let sT = sqrtf(vT / Float(n))

            var t = Vec2(0, 0)
            var I = [Float](repeating: 0, count: n), GX = I, GY = I
            var ncc: Float = 0
            for it in 0..<20 {
                var mI: Float = 0
                for k in 0..<n {
                    let x = base[k].x + t.x, y = base[k].y + t.y
                    I[k] = sampleBilinear16(b, B.w, B.h, x, y)
                    GX[k] = (sampleBilinear16(b, B.w, B.h, x + 1, y) - sampleBilinear16(b, B.w, B.h, x - 1, y)) * 0.5
                    GY[k] = (sampleBilinear16(b, B.w, B.h, x, y + 1) - sampleBilinear16(b, B.w, B.h, x, y - 1)) * 0.5
                    mI += I[k]
                }
                mI /= Float(n)
                var vI: Float = 0, cov: Float = 0
                for k in 0..<n { let d = I[k] - mI; vI += d * d; cov += d * (T[k] - mT) }
                let sI = sqrtf(vI / Float(n))
                if sI < 1e-5 { return nil }
                ncc = cov / (Float(n) * sI * max(sT, 1e-9))
                let s = sT / sI
                var h11 = 0.0, h12 = 0.0, h22 = 0.0, g1 = 0.0, g2 = 0.0
                for k in 0..<n {
                    let e = Double(s * (I[k] - mI) - (T[k] - mT))
                    let jx = Double(s * GX[k]), jy = Double(s * GY[k])
                    h11 += jx * jx; h12 += jx * jy; h22 += jy * jy
                    g1 += jx * e; g2 += jy * e
                }
                let det = h11 * h22 - h12 * h12
                if abs(det) < 1e-18 { return nil }
                let dx = -(h22 * g1 - h12 * g2) / det
                let dy = -(-h12 * g1 + h11 * g2) / det
                t += Vec2(dx, dy)
                if simd_length(t) > maxShift { return nil }
                if dx * dx + dy * dy < 1e-6 && it > 0 { break }
            }
            if ncc < minNCC { return nil }
            guard let center = camB.projectCam(M * camA.ray(pA)) else { return nil }
            return center + t
        }
    }
}
