import Foundation
import Metal
import simd

enum Projection: String, CaseIterable, Identifiable {
    case auto = "自动", planar = "平面", cylindrical = "柱面", spherical = "球面"
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .auto: return L10n.t("自动", "Auto")
        case .planar: return L10n.t("平面", "Planar")
        case .cylindrical: return L10n.t("柱面", "Cylindrical")
        case .spherical: return L10n.t("球面", "Spherical")
        }
    }

    /// 世界方向 -> 投影平面坐标（单位：弧度/焦距）
    @inline(__always) func forward(_ d: Vec3) -> Vec2? {
        switch self {
        case .planar, .auto:
            guard d.z > 1e-6 else { return nil }
            return Vec2(d.x / d.z, d.y / d.z)
        case .cylindrical:
            let r = sqrt(d.x * d.x + d.z * d.z)
            guard r > 1e-9 else { return nil }
            return Vec2(atan2(d.x, d.z), d.y / r)
        case .spherical:
            return Vec2(atan2(d.x, d.z), atan2(d.y, sqrt(d.x * d.x + d.z * d.z)))
        }
    }
    @inline(__always) func inverse(_ u: Double, _ v: Double) -> Vec3 {
        switch self {
        case .planar, .auto: return Vec3(u, v, 1)
        case .cylindrical: return Vec3(sin(u), v, cos(u))
        case .spherical: let c = cos(v); return Vec3(sin(u) * c, sin(v), cos(u) * c)
        }
    }
    var wraps: Bool { self == .cylindrical || self == .spherical }

    /// 与 inverse 相同，但三角函数由调用方按行/列预先算好
    @inline(__always) func inverse(u: Double, su: Double, cu: Double, v: Double, sv: Double, cv: Double) -> Vec3 {
        switch self {
        case .planar, .auto: return Vec3(u, v, 1)
        case .cylindrical: return Vec3(su, v, cu)
        case .spherical: return Vec3(su * cv, sv, cu * cv)
        }
    }
}

/// 水平校正：让全景的地平线水平、整体朝向居中
///
/// 摇摄时人绕竖直轴转动，各相机的 x 轴与 z 轴端点都落在以竖直方向为轴的圆上（即使整组照片都略带俯仰或横滚），
/// 所以竖直方向 = 这些端点所在平面的法向：对 x、z 轴分别去均值后求协方差，取最小特征向量。
/// 旧做法（不去均值，假定 x 轴都过原点共面）在扫过角度不到 180° 且手机略有横滚时，
/// 会把竖直方向拉向平均朝向，导致海平面一侧倾斜。
func waveCorrect(_ cams: inout [Camera]) {
    let n = Double(cams.count)
    var ySum = Vec3(0, 0, 0), zSum = Vec3(0, 0, 0), xSum = Vec3(0, 0, 0)
    for c in cams {
        xSum += c.R.columns.0
        ySum += c.R.columns.1
        zSum += c.R.columns.2
    }
    let yAvg = simd_normalize(ySum)

    func smallestEigen(_ C: [Double]) -> (Vec3, [Double]) {
        let (vals, vecs) = jacobiEigen(C, n: 3)
        var minI = 0
        for i in 1..<3 where vals[i] < vals[minI] { minI = i }
        return (Vec3(vecs[minI], vecs[3 + minI], vecs[6 + minI]), vals.sorted())
    }

    // 1) 圆平面拟合（去均值）
    var Cc = [Double](repeating: 0, count: 9)
    let xMean = xSum / n, zMean = zSum / n
    for c in cams {
        let dx = c.R.columns.0 - xMean, dz = c.R.columns.2 - zMean
        for i in 0..<3 { for j in 0..<3 { Cc[i * 3 + j] += dx[i] * dx[j] + dz[i] * dz[j] } }
    }
    var (down, sortedC) = smallestEigen(Cc)
    if simd_dot(down, yAvg) < 0 { down = -down }
    // 摇摄角足够大时平面拟合才可靠：最小特征值须远小于次小特征值（端点散布成“扁圆盘”）
    let circleOK = cams.count >= 3 && sortedC[1] > 1e-4 && sortedC[0] < 0.1 * sortedC[1] && simd_dot(down, yAvg) > 0.8

    if !circleOK {
        // 2) 退回：x 轴共面假设（不去均值）
        var C = [Double](repeating: 0, count: 9)
        for c in cams {
            let x = c.R.columns.0
            for i in 0..<3 { for j in 0..<3 { C[i * 3 + j] += x[i] * x[j] } }
        }
        let (d, sorted) = smallestEigen(C)
        down = simd_dot(d, yAvg) < 0 ? -d : d
        // 退化情况（只有两张或竖向拼接）时退回平均竖直方向
        if simd_dot(down, yAvg) < 0.8 || sorted[1] < 1e-3 * max(sorted[2], 1e-12) { down = yAvg }
    }
    var fwd = zSum - simd_dot(zSum, down) * down
    if simd_length(fwd) < 1e-9 { fwd = cams[0].R.columns.2 - simd_dot(cams[0].R.columns.2, down) * down }
    fwd = simd_normalize(fwd)
    let right = simd_normalize(simd_cross(down, fwd))
    let W = Mat3(rows: [right, down, fwd])
    for i in 0..<cams.count { cams[i].R = W * cams[i].R }
}

/// 用画面里的竖直线微调水平：楼的边缘、柱子、杆子在真实世界中是竖直的。
///
/// 相机姿态推出的竖直方向依赖拍摄习惯的假设（各张横滚或俯仰大致一致），摇摄角小、手持抖动大时会差 1° 左右。
/// 这里在每张低分辨率图上找笔直的边缘（结构张量的方向一致性高，树叶、水波等杂乱纹理被排除），
/// 每条边缘与光心确定一个平面；若它是竖直线，这个平面必然包含竖直方向 u，即 n·u = 0。
/// 对接近竖直的候选做鲁棒最小二乘求 u，并以 waveCorrect 的结果为先验；竖直线太少或方向单一时不做修改。
/// 调用前 cams 已经过 waveCorrect（世界 y 轴向下）。返回修正角度（度），未修正返回 nil。
func levelByVerticals(_ cams: inout [Camera], lumas: [(w: Int, h: Int, k: Int, px: [Float])]) -> Double? {
    let d0 = Vec3(0, 1, 0)
    let cand = sin(6.0 * .pi / 180)
    var normals: [(Vec3, Double)] = []
    let lock = NSLock()
    parallelFor(cams.count) { ci in
        let L = lumas[ci], cam = cams[ci], w = L.w, h = L.h
        guard w > 16, h > 16 else { return }
        // Sobel 梯度
        var gx = [Float](repeating: 0, count: w * h), gy = gx
        L.px.withUnsafeBufferPointer { p in
            for y in 1..<(h - 1) { for x in 1..<(w - 1) {
                let i = y * w + x
                gx[i] = (p[i - w + 1] + 2 * p[i + 1] + p[i + w + 1]) - (p[i - w - 1] + 2 * p[i - 1] + p[i + w - 1])
                gy[i] = (p[i + w - 1] + 2 * p[i + w] + p[i + w + 1]) - (p[i - w - 1] + 2 * p[i - w] + p[i - w + 1])
            } }
        }
        var local: [(Vec3, Double)] = []
        let r = 3
        var y = r + 1
        while y < h - r - 1 {
            var x = r + 1
            while x < w - r - 1 {
                defer { x += 2 }
                let i = y * w + x
                let m2 = gx[i] * gx[i] + gy[i] * gy[i]
                if m2 < 0.04 { continue }   // 编码域亮度差约 0.05 以上的边缘
                // 7×7 结构张量：方向一致性
                var sxx: Float = 0, syy: Float = 0, sxy: Float = 0
                for dy in -r...r { for dx in -r...r {
                    let j = i + dy * w + dx
                    sxx += gx[j] * gx[j]; syy += gy[j] * gy[j]; sxy += gx[j] * gy[j]
                } }
                let tr = sxx + syy
                if tr < 1e-6 { continue }
                let coh = ((sxx - syy) * (sxx - syy) + 4 * sxy * sxy).squareRoot() / tr
                if coh < 0.9 { continue }
                // 边缘方向（垂直于主梯度方向）
                let ang = 0.5 * atan2(2 * sxy, sxx - syy)
                let tx = Double(-sinf(ang)), ty = Double(cosf(ang))
                let k = Double(L.k)
                let p = Vec2((Double(x) + 0.5) * k - 0.5, (Double(y) + 0.5) * k - 0.5)
                let q = p + Vec2(tx, ty) * (8 * k)
                let a = cam.R * cam.ray(p), b = cam.R * cam.ray(q)
                var n = simd_cross(a, b)
                let ln = simd_length(n)
                if ln < 1e-12 { continue }
                n /= ln
                if abs(simd_dot(n, d0)) > cand { continue }
                local.append((n, Double(m2) * Double(coh)))
            }
            y += 2
        }
        lock.lock(); normals.append(contentsOf: local); lock.unlock()
    }
    guard normals.count >= 200 else { return nil }

    // 竖直线须分布在足够不同的方位上，否则只能约束一个分量
    var Cn = [Double](repeating: 0, count: 9)
    var wsum = 0.0
    for (n, w) in normals { for i in 0..<3 { for j in 0..<3 { Cn[i * 3 + j] += w * n[i] * n[j] } }; wsum += w }
    let (vals0, _) = jacobiEigen(Cn, n: 3)
    let sv = vals0.sorted()
    if sv[1] < 0.05 * sv[2] { return nil }

    // 鲁棒求解 u：Σ w·ρ(n·u) + 先验 λ(u_x² + u_z²)
    let sigma = sin(0.5 * .pi / 180)
    let lambda = 0.3 * wsum
    var u = d0
    for _ in 0..<6 {
        var C = [Double](repeating: 0, count: 9)
        var inl = 0.0
        for (n, w) in normals {
            let e = simd_dot(n, u) / sigma
            let wr = w / (1 + e * e)
            inl += wr
            for i in 0..<3 { for j in 0..<3 { C[i * 3 + j] += wr * n[i] * n[j] } }
        }
        // 先验：倾向保持 waveCorrect 的竖直方向
        let pl = lambda * inl / wsum
        C[0] += pl; C[8] += pl
        let (vals, vecs) = jacobiEigen(C, n: 3)
        var mi = 0
        for i in 1..<3 where vals[i] < vals[mi] { mi = i }
        var nu = Vec3(vecs[mi], vecs[3 + mi], vecs[6 + mi])
        if simd_dot(nu, d0) < 0 { nu = -nu }
        u = simd_normalize(nu)
    }
    let angle = acos(min(1, simd_dot(u, d0))) * 180 / .pi
    if angle < 0.05 || angle > 4 { return nil }
    // 把 u 转到 +y：绕 u×d0 的最小旋转
    let axis = simd_normalize(simd_cross(u, d0))
    let Q = expRot(axis * (angle * .pi / 180))
    for i in 0..<cams.count { cams[i].R = Q * cams[i].R }
    return angle
}

/// 图像边缘及内部采样点在投影平面上的覆盖范围
func angularBounds(_ cam: Camera, proj: Projection) -> (minU: Double, maxU: Double, minV: Double, maxV: Double)? {
    var us: [Double] = [], vs: [Double] = []
    let steps = 24
    for j in 0...steps {
        for i in 0...steps {
            // 边缘全采样，内部稀疏采样
            if !(i == 0 || j == 0 || i == steps || j == steps) && (i % 4 != 0 || j % 4 != 0) { continue }
            let p = Vec2(Double(i) / Double(steps) * Double(cam.w - 1), Double(j) / Double(steps) * Double(cam.h - 1))
            guard let q = proj.forward(cam.R * cam.ray(p)) else { return nil }
            us.append(q.x); vs.append(q.y)
        }
    }
    var minU = us.min()!, maxU = us.max()!
    if proj.wraps && maxU - minU > .pi { minU = -.pi; maxU = .pi }
    return (minU, maxU, vs.min()!, vs.max()!)
}

/// 选择投影方式
func chooseProjection(_ cams: [Camera]) -> Projection {
    var minU = Double.infinity, maxU = -Double.infinity, minV = Double.infinity, maxV = -Double.infinity
    for c in cams {
        guard let b = angularBounds(c, proj: .spherical) else { return .spherical }
        minU = min(minU, b.minU); maxU = max(maxU, b.maxU); minV = min(minV, b.minV); maxV = max(maxV, b.maxV)
    }
    let hSpan = maxU - minU, vSpan = maxV - minV
    let deg = 180 / Double.pi
    // 平面投影的边缘拉伸随视角增大：总视角 30° 时边缘约 3.5%，60° 时约 15%。水平摇摄的全景从 30° 起就用柱面
    if hSpan * deg < 30 && vSpan * deg < 30 { return .planar }
    if vSpan * deg < 100 { return .cylindrical }
    return .spherical
}

// MARK: - 映射

/// 全景像素 -> 源图像素
struct WarpMap {
    let proj: Projection
    let scale: Double          // 全景像素 / 投影单位
    let Rt: Mat3               // 世界 -> 相机
    let fx: Double, fy: Double, cx: Double, cy: Double
    let w: Int, h: Int
    /// 渲染前的旋转 / 地平线校正：画布坐标先经它换回校正前的全景像素（nil = 不校正）
    let pre: PreXform?

    init(cam: Camera, proj: Projection, scale: Double, srcScaleX: Double = 1, srcScaleY: Double = 1, w: Int? = nil, h: Int? = nil, pre: PreXform? = nil) {
        self.proj = proj; self.scale = scale; self.pre = pre
        Rt = cam.R.transpose
        let ww = w ?? cam.w, hh = h ?? cam.h
        self.w = ww; self.h = hh
        fx = cam.f * srcScaleX; fy = cam.f * srcScaleY
        cx = Double(ww - 1) / 2; cy = Double(hh - 1) / 2
    }
    /// 世界方向 -> 源图像素
    @inline(__always) func project(_ d: Vec3) -> Vec2? {
        let c = Rt * d
        guard c.z > 1e-9 else { return nil }
        let x = fx * c.x / c.z + cx, y = fy * c.y / c.z + cy
        guard x >= -0.5, y >= -0.5, x <= Double(w) - 0.5, y <= Double(h) - 0.5 else { return nil }
        return Vec2(x, y)
    }
    @inline(__always) func map(_ X: Double, _ Y: Double) -> Vec2? {
        var X = X, Y = Y
        if let pre { let p = pre.inverse(X, Y); X = p.x; Y = p.y }
        let c = Rt * proj.inverse(X / scale, Y / scale)
        guard c.z > 1e-9 else { return nil }
        let x = fx * c.x / c.z + cx, y = fy * c.y / c.z + cy
        guard x >= -0.5, y >= -0.5, x <= Double(w) - 0.5, y <= Double(h) - 0.5 else { return nil }
        return Vec2(x, y)
    }
    /// 接缝权重：距离图像边缘越远越大
    @inline(__always) func weight(_ p: Vec2) -> Double {
        let dx = min(p.x + 0.5, Double(w) - 0.5 - p.x) / Double(w)
        let dy = min(p.y + 0.5, Double(h) - 0.5 - p.y) / Double(h)
        return max(dx, 0) * max(dy, 0)
    }
}

struct IRect: Equatable { var x0: Int, y0: Int, x1: Int, y1: Int
    var w: Int { x1 - x0 }; var h: Int { y1 - y0 }
    var isEmpty: Bool { x1 <= x0 || y1 <= y0 }
    func intersect(_ o: IRect) -> IRect { IRect(x0: max(x0, o.x0), y0: max(y0, o.y0), x1: min(x1, o.x1), y1: min(y1, o.y1)) }
}

// MARK: - 金字塔

/// 并行处理一段连续数据（按块划分）
func parallelChunks(_ n: Int, _ body: (Range<Int>) -> Void) {
    let chunk = 1 << 16
    let k = (n + chunk - 1) / chunk
    parallelFor(k) { i in body((i * chunk)..<min(n, (i + 1) * chunk)) }
}

/// 二项式 [1 4 6 4 1]/16 下采样（任意尺寸，输出 ⌈w/2⌉×⌈h/2⌉，边界钳位），写入 dst
func pyrDown(_ src: UnsafePointer<Float>, _ w: Int, _ h: Int, into dst: UnsafeMutablePointer<Float>, scratch: UnsafeMutablePointer<Float>? = nil) {
    let w2 = (w + 1) / 2, h2 = (h + 1) / 2
    let t = scratch ?? UnsafeMutablePointer<Float>.allocate(capacity: w2 * h)
    defer { if scratch == nil { t.deallocate() } }
    parallelFor(h) { y in
        let row = src + y * w, o = t + y * w2
        for x in 0..<w2 {
            let c = 2 * x
            let a = row[max(c - 2, 0)], b = row[max(c - 1, 0)], m = row[min(c, w - 1)]
            let d = row[min(c + 1, w - 1)], e = row[min(c + 2, w - 1)]
            o[x] = (a + e + 4 * (b + d) + 6 * m) * (1 / 16)
        }
    }
    parallelFor(h2) { y in
        let c = 2 * y
        let r0 = t + max(c - 2, 0) * w2, r1 = t + max(c - 1, 0) * w2, r2 = t + min(c, h - 1) * w2
        let r3 = t + min(c + 1, h - 1) * w2, r4 = t + min(c + 2, h - 1) * w2
        let o = dst + y * w2
        for x in 0..<w2 { o[x] = (r0[x] + r4[x] + 4 * (r1[x] + r3[x]) + 6 * r2[x]) * (1 / 16) }
    }
}

/// 上采样 (⌈w/2⌉×⌈h/2⌉) -> (w×h)，写入 dst
func pyrUp(_ src: UnsafePointer<Float>, to w: Int, _ h: Int, into dst: UnsafeMutablePointer<Float>, scratch: UnsafeMutablePointer<Float>? = nil) {
    let ws = (w + 1) / 2, hs = (h + 1) / 2
    let t = scratch ?? UnsafeMutablePointer<Float>.allocate(capacity: w * hs)
    defer { if scratch == nil { t.deallocate() } }
    parallelFor(hs) { y in
        let row = src + y * ws, o = t + y * w
        for i in 0..<ws {
            let l = row[max(i - 1, 0)], c = row[i], r = row[min(i + 1, ws - 1)]
            o[2 * i] = (l + 6 * c + r) * 0.125
            if 2 * i + 1 < w { o[2 * i + 1] = (c + r) * 0.5 }
        }
    }
    parallelFor(hs) { i in
        let l = t + max(i - 1, 0) * w, c = t + i * w, r = t + min(i + 1, hs - 1) * w
        let e = dst + (2 * i) * w
        for x in 0..<w { e[x] = (l[x] + 6 * c[x] + r[x]) * 0.125 }
        if 2 * i + 1 < h {
            let od = dst + (2 * i + 1) * w
            for x in 0..<w { od[x] = (c[x] + r[x]) * 0.5 }
        }
    }
}

func pyrDown(_ src: UnsafePointer<Float>, _ w: Int, _ h: Int) -> [Float] {
    let n = ((w + 1) / 2) * ((h + 1) / 2)
    return [Float](unsafeUninitializedCapacity: n) { b, c in pyrDown(src, w, h, into: b.baseAddress!); c = n }
}

/// Pull–push 填补无效像素，避免金字塔融合时黑边渗入。data 为 channels 个连续平面
/// 指针版本（重采样缓冲为 CPU / GPU 共享内存）。注意不能与数组版本同名：`&array` 会隐式转成指针，
/// 同名时下面对数组版本的调用会解析回自己，无限递归并不断复制缓冲
func fillHolesInPlace(_ D: UnsafeMutablePointer<Float>, channels nc: Int, valid V: UnsafePointer<Float>, w: Int, h: Int) {
    let pl = w * h
    var hole = false
    for i in 0..<pl where V[i] <= 0 { hole = true; break }
    if w < 2 || h < 2 || !hole { return }
    // 与数组版本相同：降到半分辨率递归补洞，再把空洞处双线性插值回来（只在顶层直接读写共享缓冲，不复制整块数据）
    let w2 = (w + 1) / 2, h2 = (h + 1) / 2, pl2 = w2 * h2
    var small = [Float](repeating: 0, count: pl2 * nc)
    var sv = [Float](repeating: 0, count: pl2)
    small.withUnsafeMutableBufferPointer { sp in
    sv.withUnsafeMutableBufferPointer { svp in
        let S = sp.baseAddress!, SV = svp.baseAddress!
        parallelFor(h2) { y in
            for x in 0..<w2 {
                var ws: Float = 0
                var acc = SIMD8<Float>(repeating: 0)
                for dy in 0..<2 { for dx in 0..<2 {
                    let xx = 2 * x + dx, yy = 2 * y + dy
                    if xx >= w || yy >= h { continue }
                    let v = V[yy * w + xx]
                    if v > 0 { ws += v; for c in 0..<nc { acc[c] += v * D[c * pl + yy * w + xx] } }
                } }
                if ws > 0 {
                    for c in 0..<nc { S[c * pl2 + y * w2 + x] = acc[c] / ws }
                    SV[y * w2 + x] = 1
                }
            }
        }
    } }
    if !sv.contains(where: { $0 > 0 }) { return }
    fillHoles(&small, channels: nc, valid: sv, w: w2, h: h2)
    small.withUnsafeBufferPointer { sp in
        let S = sp.baseAddress!
        parallelFor(h) { y in
            for x in 0..<w where V[y * w + x] <= 0 {
                let fx = min(max((Float(x) + 0.5) / 2 - 0.5, 0), Float(w2 - 1))
                let fy = min(max((Float(y) + 0.5) / 2 - 0.5, 0), Float(h2 - 1))
                for c in 0..<nc { D[c * pl + y * w + x] = sampleBilinear(S + c * pl2, w2, h2, fx, fy) }
            }
        }
    }
}

func fillHoles(_ data: inout [Float], channels nc: Int, valid: [Float], w: Int, h: Int) {
    if w < 2 || h < 2 || !valid[0..<(w * h)].contains(where: { $0 <= 0 }) { return }
    let pl = w * h
    let w2 = (w + 1) / 2, h2 = (h + 1) / 2, pl2 = w2 * h2
    var small = [Float](repeating: 0, count: pl2 * nc)
    var sv = [Float](repeating: 0, count: pl2)
    data.withUnsafeBufferPointer { dp in
    valid.withUnsafeBufferPointer { vp in
    small.withUnsafeMutableBufferPointer { sp in
    sv.withUnsafeMutableBufferPointer { svp in
        let D = dp.baseAddress!, V = vp.baseAddress!, S = sp.baseAddress!, SV = svp.baseAddress!
        parallelFor(h2) { y in
            for x in 0..<w2 {
                var ws: Float = 0
                var acc = SIMD8<Float>(repeating: 0)
                for dy in 0..<2 { for dx in 0..<2 {
                    let xx = 2 * x + dx, yy = 2 * y + dy
                    if xx >= w || yy >= h { continue }
                    let v = V[yy * w + xx]
                    if v > 0 { ws += v; for c in 0..<nc { acc[c] += v * D[c * pl + yy * w + xx] } }
                } }
                if ws > 0 {
                    for c in 0..<nc { S[c * pl2 + y * w2 + x] = acc[c] / ws }
                    SV[y * w2 + x] = 1
                }
            }
        }
    } } } }
    if !sv.contains(where: { $0 > 0 }) { return }
    fillHoles(&small, channels: nc, valid: sv, w: w2, h: h2)
    small.withUnsafeBufferPointer { sp in
    data.withUnsafeMutableBufferPointer { dp in
    valid.withUnsafeBufferPointer { vp in
        let S = sp.baseAddress!, D = dp.baseAddress!, V = vp.baseAddress!
        parallelFor(h) { y in
            for x in 0..<w where V[y * w + x] <= 0 {
                let fx = min(max((Float(x) + 0.5) / 2 - 0.5, 0), Float(w2 - 1))
                let fy = min(max((Float(y) + 0.5) / 2 - 0.5, 0), Float(h2 - 1))
                for c in 0..<nc { D[c * pl + y * w + x] = sampleBilinear(S + c * pl2, w2, h2, fx, fy) }
            }
        }
    } } }
}

/// 全景裁剪矩形（直方图栈法枚举所有极大矩形）。
/// 全景更看重宽度：取 宽³·高 最大的矩形——多保留 1% 宽度值得牺牲约 3% 高度，反之则不值得。
func largestRectangle(_ mask: [Bool], w: Int, h: Int) -> IRect? {
    var heights = [Int](repeating: 0, count: w)
    var best: IRect?
    var bestScore = 0.0
    for y in 0..<h {
        for x in 0..<w { heights[x] = mask[y * w + x] ? heights[x] + 1 : 0 }
        var stack: [Int] = []
        for x in 0...w {
            let hh = x < w ? heights[x] : 0
            while let top = stack.last, heights[top] >= hh {
                stack.removeLast()
                let height = heights[top]
                if height == 0 { continue }
                let left = stack.last.map { $0 + 1 } ?? 0
                let r = IRect(x0: left, y0: y - height + 1, x1: x, y1: y + 1)
                let score = pow(Double(r.w), 3) * Double(r.h)
                if score > bestScore { bestScore = score; best = r }
            }
            stack.append(x)
        }
    }
    return best
}

// MARK: - 多频段融合

final class MultiBandBlender {
    let W: Int, H: Int, levels: Int, channels: Int
    let dims: [(w: Int, h: Int)]   // 每层画布尺寸（⌈/2⌉ 递推）
    // 各层累加缓冲（CPU / GPU 共享内存）：acc 为 channels 个连续平面，wsum 为权重
    private var acc: [SharedFloats?]
    private var wsum: [SharedFloats?]
    private let gpu = GPUResampler.shared
    // 在各张图之间复用的工作缓冲（避免反复分配大块内存导致缺页）
    private var cap = 0
    private var scratch: UnsafeMutablePointer<Float>?
    private var upBuf: SharedFloats?
    private var gBufs: [SharedFloats] = []
    private var mBufs: [SharedFloats] = []

    init(w: Int, h: Int, levels: Int, channels: Int) {
        W = w; H = h; self.levels = levels; self.channels = channels
        var d: [(w: Int, h: Int)] = [(w, h)]
        for _ in 0..<levels { let p = d.last!; d.append(((p.w + 1) / 2, (p.h + 1) / 2)) }
        dims = d
        let g = GPUResampler.shared
        acc = d.map { SharedFloats(count: $0.w * $0.h * channels, gpu: g) }
        wsum = d.map { SharedFloats(count: $0.w * $0.h, gpu: g) }
    }

    deinit { release() }
    private func release() {
        scratch?.deallocate()
        scratch = nil; upBuf = nil; gBufs = []; mBufs = []; cap = 0
    }
    private func ensure(_ w: Int, _ h: Int) {
        let need = (w + 2) * (h + 2)
        if need <= cap { return }
        release()
        cap = need
        scratch = .allocate(capacity: need / 2 + w + h + 16)
        upBuf = SharedFloats(count: need, gpu: gpu)
        gBufs = (0..<2).map { _ in SharedFloats(count: (need / 4 + w + h) * channels, gpu: gpu) }
        mBufs = (0..<2).map { _ in SharedFloats(count: need / 4 + w + h, gpu: gpu) }
    }

    /// 添加一张图块（起点对齐到 2^levels，宽高任意；data 为 channels 个连续平面），边建拉普拉斯金字塔边累加
    func feed(data: [Float], mask: [Float], rect: IRect) {
        data.withUnsafeBufferPointer { dp in
        mask.withUnsafeBufferPointer { mp in
            feed(data: dp.baseAddress!, mask: mp.baseAddress!, rect: rect)
        } }
    }

    /// 共享缓冲版本：有 GPU 时整块金字塔在 GPU 上完成（一个命令缓冲），否则走 CPU
    func feed(data: SharedFloats, mask: SharedFloats, rect: IRect) {
        ensure(rect.w, rect.h)
        if let gpu, let db = data.mtl, let mb = mask.mtl, feedGPU(gpu, data: db, mask: mb, rect: rect) { return }
        feed(data: UnsafePointer(data.ptr), mask: UnsafePointer(mask.ptr), rect: rect)
    }

    private func feedGPU(_ gpu: GPUResampler, data: MTLBuffer, mask: MTLBuffer, rect: IRect) -> Bool {
        guard let up = upBuf?.mtl, gBufs.allSatisfy({ $0.mtl != nil }), mBufs.allSatisfy({ $0.mtl != nil }),
              acc.allSatisfy({ $0?.mtl != nil }), wsum.allSatisfy({ $0?.mtl != nil }),
              let cb = gpu.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
        struct PyrP { var w, h, w2, h2, srcPlane, dstPlane: Int32 }
        struct AccP { var pw, ph, ox, oy, LW, LP, gPlane, c, last: Int32 }
        let nc = channels
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        var G = data, M = mask
        var pw = rect.w, ph = rect.h
        for l in 0...levels {
            let pl = pw * ph, pw2 = (pw + 1) / 2, ph2 = (ph + 1) / 2, pl2 = pw2 * ph2
            let ox = rect.x0 >> l, oy = rect.y0 >> l, LW = dims[l].w, LP = dims[l].w * dims[l].h
            let nextG = gBufs[l % 2].mtl!, nextM = mBufs[l % 2].mtl!
            let A = acc[l]!.mtl!, WS = wsum[l]!.mtl!
            if l < levels {
                // 下一层 G（全部通道）
                var p = PyrP(w: Int32(pw), h: Int32(ph), w2: Int32(pw2), h2: Int32(ph2), srcPlane: Int32(pl), dstPlane: Int32(pl2))
                enc.setComputePipelineState(gpu.pyrDownP)
                enc.setBytes(&p, length: MemoryLayout<PyrP>.stride, index: 0)
                enc.setBuffer(G, offset: 0, index: 1); enc.setBuffer(nextG, offset: 0, index: 2)
                enc.dispatchThreads(MTLSize(width: pw2, height: ph2, depth: nc), threadsPerThreadgroup: tg)
            }
            for c in 0..<nc {
                if l < levels {
                    var p = PyrP(w: Int32(pw), h: Int32(ph), w2: Int32(pw2), h2: Int32(ph2), srcPlane: Int32(pl2), dstPlane: Int32(pl))
                    enc.setComputePipelineState(gpu.pyrUpP)
                    enc.setBytes(&p, length: MemoryLayout<PyrP>.stride, index: 0)
                    enc.setBuffer(nextG, offset: c * pl2 * 4, index: 1); enc.setBuffer(up, offset: 0, index: 2)
                    enc.dispatchThreads(MTLSize(width: pw, height: ph, depth: 1), threadsPerThreadgroup: tg)
                }
                var a = AccP(pw: Int32(pw), ph: Int32(ph), ox: Int32(ox), oy: Int32(oy), LW: Int32(LW), LP: Int32(LP),
                             gPlane: Int32(pl), c: Int32(c), last: l == levels ? 1 : 0)
                enc.setComputePipelineState(gpu.accumP)
                enc.setBytes(&a, length: MemoryLayout<AccP>.stride, index: 0)
                enc.setBuffer(G, offset: 0, index: 1); enc.setBuffer(up, offset: 0, index: 2); enc.setBuffer(M, offset: 0, index: 3)
                enc.setBuffer(A, offset: 0, index: 4); enc.setBuffer(WS, offset: 0, index: 5)
                enc.dispatchThreads(MTLSize(width: pw, height: ph, depth: 1), threadsPerThreadgroup: tg)
            }
            if l < levels {
                var p = PyrP(w: Int32(pw), h: Int32(ph), w2: Int32(pw2), h2: Int32(ph2), srcPlane: Int32(pl), dstPlane: Int32(pl2))
                enc.setComputePipelineState(gpu.pyrDownP)
                enc.setBytes(&p, length: MemoryLayout<PyrP>.stride, index: 0)
                enc.setBuffer(M, offset: 0, index: 1); enc.setBuffer(nextM, offset: 0, index: 2)
                enc.dispatchThreads(MTLSize(width: pw2, height: ph2, depth: 1), threadsPerThreadgroup: tg)
                G = nextG; M = nextM
                pw = pw2; ph = ph2
            }
        }
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed
    }

    func feed(data: UnsafePointer<Float>, mask: UnsafePointer<Float>, rect: IRect) {
        ensure(rect.w, rect.h)
        let nc = channels
        let T = scratch!, U = upBuf!.ptr
        var G = data
        var M = mask
        var pw = rect.w, ph = rect.h
        for l in 0...levels {
            let pl = pw * ph, pw2 = (pw + 1) / 2, ph2 = (ph + 1) / 2, pl2 = pw2 * ph2
            let ox = rect.x0 >> l, oy = rect.y0 >> l, LW = dims[l].w, LP = dims[l].w * dims[l].h
            let nextG = gBufs[l % 2].ptr, nextM = mBufs[l % 2].ptr
            let A = acc[l]!.ptr, WS = wsum[l]!.ptr
            let m = M
            parallelFor(ph) { y in
                let src = y * pw, dst = (oy + y) * LW + ox
                for x in 0..<pw { WS[dst + x] += m[src + x] }
            }
            // acc += (G − up(down(G))) · mask
            for c in 0..<nc {
                let g0 = G + c * pl
                if l < levels {
                    pyrDown(g0, pw, ph, into: nextG + c * pl2, scratch: T)
                    pyrUp(nextG + c * pl2, to: pw, ph, into: U, scratch: T)
                }
                let last = l == levels
                parallelFor(ph) { y in
                    let src = y * pw
                    let g = g0 + src, a = A + c * LP + (oy + y) * LW + ox, mm = m + src
                    if last {
                        for x in 0..<pw { a[x] += g[x] * mm[x] }
                    } else {
                        let u = U + src
                        for x in 0..<pw { a[x] += (g[x] - u[x]) * mm[x] }
                    }
                }
            }
            if l < levels {
                pyrDown(M, pw, ph, into: nextM, scratch: T)
                G = UnsafePointer(nextG); M = UnsafePointer(nextM)
                pw = pw2; ph = ph2
            }
        }
    }

    /// 归一化并重建；返回结果（channels 个连续平面，W×H）与 level0 覆盖权重
    func result() -> (SharedFloats, SharedFloats) {
        let nc = channels
        release()
        for l in 0...levels {
            let n = dims[l].w * dims[l].h
            let A = acc[l]!.ptr, WS = wsum[l]!.ptr
            parallelChunks(n) { r in
                for i in r {
                    let s = WS[i], inv: Float = s > 1e-8 ? 1 / s : 0
                    for c in 0..<nc { A[c * n + i] *= inv }
                }
            }
            if l > 0 { wsum[l] = nil }
        }
        var cur = acc[levels]!
        acc[levels] = nil
        for l in stride(from: levels - 1, through: 0, by: -1) {
            let (w, h) = dims[l], (ws, hs) = dims[l + 1], n = w * h
            let nxt = acc[l]!
            acc[l] = nil
            let up = UnsafeMutablePointer<Float>.allocate(capacity: n)
            let t = UnsafeMutablePointer<Float>.allocate(capacity: w * hs + 16)
            defer { up.deallocate(); t.deallocate() }
            for c in 0..<nc {
                pyrUp(cur.ptr + c * ws * hs, to: w, h, into: up, scratch: t)
                let dst = nxt.ptr + c * n
                parallelChunks(n) { r in for i in r { dst[i] += up[i] } }
            }
            cur = nxt
        }
        let cover = wsum[0]!
        acc = []; wsum = []
        return (cur, cover)
    }
}
