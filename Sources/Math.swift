import Foundation
import simd
import Accelerate

typealias Vec2 = SIMD2<Double>
typealias Vec3 = SIMD3<Double>
typealias Mat3 = simd_double3x3

// MARK: - 平面图像（通道分离存储）

struct Planar {
    var w: Int, h: Int, c: Int
    var data: [Float]
    init(w: Int, h: Int, c: Int, fill: Float = 0) {
        self.w = w; self.h = h; self.c = c
        data = [Float](repeating: fill, count: w * h * c)
    }
    var plane: Int { w * h }
}

/// HDR 与 SDR 的暗部偏移（线性）：合成时比值按 (HDR + ε) / (SDR + ε) 计算，写增益图时用同一偏移，增益图正好等于融合的比值
let hdrOffset: Float = 1.0 / 64

// sRGB / Display P3 共用的传递函数（扩展到负值和 >1）
@inline(__always) func tfDecode(_ v: Float) -> Float {
    let a = abs(v)
    let r = a <= 0.04045 ? a / 12.92 : powf((a + 0.055) / 1.055, 2.4)
    return v < 0 ? -r : r
}
@inline(__always) func tfEncode(_ v: Float) -> Float {
    let a = abs(v)
    let r = a <= 0.0031308 ? a * 12.92 : 1.055 * powf(a, 1 / 2.4) - 0.055
    return v < 0 ? -r : r
}

// Display P3 亮度系数
let lumaR: Float = 0.2289746, lumaG: Float = 0.6917385, lumaB: Float = 0.0792869

func parallelFor(_ n: Int, _ body: (Int) -> Void) {
    if n <= 0 { return }
    DispatchQueue.concurrentPerform(iterations: n, execute: body)
}

// MARK: - 采样

@inline(__always) func sampleBilinear(_ p: UnsafePointer<Float>, _ w: Int, _ h: Int, _ x: Float, _ y: Float) -> Float {
    let xc = min(max(x, 0), Float(w - 1)), yc = min(max(y, 0), Float(h - 1))
    let x0 = Int(xc), y0 = Int(yc)
    let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
    let fx = xc - Float(x0), fy = yc - Float(y0)
    let a = p[y0 * w + x0], b = p[y0 * w + x1], c = p[y1 * w + x0], d = p[y1 * w + x1]
    return (a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy
}

@inline(__always) func sampleBilinear16(_ p: UnsafePointer<UInt16>, _ w: Int, _ h: Int, _ x: Double, _ y: Double) -> Float {
    let xc = min(max(x, 0), Double(w - 1)), yc = min(max(y, 0), Double(h - 1))
    let x0 = Int(xc), y0 = Int(yc)
    let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
    let fx = Float(xc - Double(x0)), fy = Float(yc - Double(y0))
    let a = Float(p[y0 * w + x0]), b = Float(p[y0 * w + x1]), c = Float(p[y1 * w + x0]), d = Float(p[y1 * w + x1])
    return ((a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy) * (1 / 65535)
}

// Catmull-Rom（Keys a = -0.5）权重
@inline(__always) func cubicWeights(_ t: Float) -> (Float, Float, Float, Float) {
    let w0 = ((-0.5 * t + 1) * t - 0.5) * t
    let w1 = ((1.5 * t - 2.5) * t) * t + 1
    let w2 = ((-1.5 * t + 2) * t + 0.5) * t
    let w3 = ((0.5 * t - 0.5) * t) * t
    return (w0, w1, w2, w3)
}

// MARK: - 可分离高斯模糊

func gaussianBlur(_ src: [Float], w: Int, h: Int, sigma: Float) -> [Float] {
    guard w > 0, h > 0, sigma > 0 else { return src }
    let r = max(1, Int(ceil(sigma * 3)))
    var k = [Float](repeating: 0, count: 2 * r + 1)
    var s: Float = 0
    for i in -r...r { let v = expf(-Float(i * i) / (2 * sigma * sigma)); k[i + r] = v; s += v }
    for i in 0..<k.count { k[i] /= s }
    var tmp = [Float](repeating: 0, count: w * h)
    var out = [Float](repeating: 0, count: w * h)
    k.withUnsafeBufferPointer { kp in
        let K = kp.baseAddress!
        src.withUnsafeBufferPointer { sp in
            tmp.withUnsafeMutableBufferPointer { tp in
                let s = sp.baseAddress!, t = tp.baseAddress!
                parallelFor(h) { y in
                    let sr = s + y * w, tr = t + y * w
                    if w > 2 * r {
                        let interior = vDSP_Length(w - 2 * r)
                        for idx in 0..<(2 * r + 1) {
                            var wt = K[idx]
                            let offset = idx - r
                            vDSP_vsma(sr + r + offset, 1, &wt, tr + r, 1, tr + r, 1, interior)
                        }
                        for x in 0..<r {
                            var acc: Float = 0
                            for i in -r...r { acc += K[i + r] * sr[min(max(x + i, 0), w - 1)] }
                            tr[x] = acc
                        }
                        for x in (w - r)..<w {
                            var acc: Float = 0
                            for i in -r...r { acc += K[i + r] * sr[min(max(x + i, 0), w - 1)] }
                            tr[x] = acc
                        }
                    } else {
                        for x in 0..<w {
                            var acc: Float = 0
                            for i in -r...r { acc += K[i + r] * sr[min(max(x + i, 0), w - 1)] }
                            tr[x] = acc
                        }
                    }
                }
            }
        }
        tmp.withUnsafeBufferPointer { tp in
            out.withUnsafeMutableBufferPointer { op in
                let t = tp.baseAddress!, o = op.baseAddress!
                let colTile = 256
                let rowTile = 16
                let colGroups = (w + colTile - 1) / colTile
                let rowGroups = (h + rowTile - 1) / rowTile
                parallelFor(rowGroups * colGroups) { job in
                    let rg = job / colGroups, cg = job % colGroups
                    let y0 = rg * rowTile, y1 = min(h, y0 + rowTile)
                    let x0 = cg * colTile, n = min(w, x0 + colTile) - x0
                    let vlen = vDSP_Length(n)
                    for y in y0..<y1 {
                        let dst = o + y * w + x0
                        for idx in 0..<(2 * r + 1) {
                            var wt = K[idx]
                            let yy = min(max(y + idx - r, 0), h - 1)
                            vDSP_vsma(t + yy * w + x0, 1, &wt, dst, 1, dst, 1, vlen)
                        }
                    }
                }
            }
        }
    }
    return out
}

// MARK: - 小型线性代数

/// 对称矩阵 Jacobi 特征分解；返回特征值与按列存储的特征向量（v[r*n+c] 为第 c 个向量的第 r 分量）
func jacobiEigen(_ m: [Double], n: Int) -> ([Double], [Double]) {
    var a = m
    var v = [Double](repeating: 0, count: n * n)
    for i in 0..<n { v[i * n + i] = 1 }
    for _ in 0..<100 {
        var off = 0.0
        for p in 0..<n { for q in (p + 1)..<n { off += a[p * n + q] * a[p * n + q] } }
        if off < 1e-24 { break }
        for p in 0..<n {
            for q in (p + 1)..<n {
                let apq = a[p * n + q]
                if abs(apq) < 1e-300 { continue }
                let theta = (a[q * n + q] - a[p * n + p]) / (2 * apq)
                let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + sqrt(theta * theta + 1))
                let c = 1 / sqrt(t * t + 1), s = t * c
                for k in 0..<n {
                    let akp = a[k * n + p], akq = a[k * n + q]
                    a[k * n + p] = c * akp - s * akq
                    a[k * n + q] = s * akp + c * akq
                }
                for k in 0..<n {
                    let apk = a[p * n + k], aqk = a[q * n + k]
                    a[p * n + k] = c * apk - s * aqk
                    a[q * n + k] = s * apk + c * aqk
                }
                for k in 0..<n {
                    let vkp = v[k * n + p], vkq = v[k * n + q]
                    v[k * n + p] = c * vkp - s * vkq
                    v[k * n + q] = s * vkp + c * vkq
                }
            }
        }
    }
    return ((0..<n).map { a[$0 * n + $0] }, v)
}

/// 高斯消元（部分主元）
func solveLinear(_ A: [Double], _ b: [Double], n: Int) -> [Double]? {
    var a = A, x = b
    for col in 0..<n {
        var piv = col
        for r in (col + 1)..<max(col + 1, n) where abs(a[r * n + col]) > abs(a[piv * n + col]) { piv = r }
        if abs(a[piv * n + col]) < 1e-300 { return nil }
        if piv != col {
            for k in 0..<n { a.swapAt(col * n + k, piv * n + k) }
            x.swapAt(col, piv)
        }
        let d = a[col * n + col]
        for r in (col + 1)..<max(col + 1, n) {
            let f = a[r * n + col] / d
            if f == 0 { continue }
            for k in col..<n { a[r * n + k] -= f * a[col * n + k] }
            x[r] -= f * x[col]
        }
    }
    for r in stride(from: n - 1, through: 0, by: -1) {
        var s = x[r]
        for k in (r + 1)..<max(r + 1, n) { s -= a[r * n + k] * x[k] }
        x[r] = s / a[r * n + r]
    }
    return x
}

func skew(_ k: Vec3) -> Mat3 {
    Mat3(rows: [Vec3(0, -k.z, k.y), Vec3(k.z, 0, -k.x), Vec3(-k.y, k.x, 0)])
}

/// 旋转向量 -> 旋转矩阵（Rodrigues）
func expRot(_ w: Vec3) -> Mat3 {
    let th = simd_length(w)
    let I = matrix_identity_double3x3
    if th < 1e-12 { return I + skew(w) }
    let K = skew(w / th)
    return I + sin(th) * K + (1 - cos(th)) * (K * K)
}

/// Horn 四元数法：求 R 使 b ≈ R a
func hornRotation(_ a: [Vec3], _ b: [Vec3]) -> Mat3 {
    var S = [Double](repeating: 0, count: 9)
    for k in 0..<a.count {
        for i in 0..<3 { for j in 0..<3 { S[i * 3 + j] += a[k][i] * b[k][j] } }
    }
    let (xx, xy, xz) = (S[0], S[1], S[2])
    let (yx, yy, yz) = (S[3], S[4], S[5])
    let (zx, zy, zz) = (S[6], S[7], S[8])
    let N: [Double] = [
        xx + yy + zz, yz - zy, zx - xz, xy - yx,
        yz - zy, xx - yy - zz, xy + yx, zx + xz,
        zx - xz, xy + yx, -xx + yy - zz, yz + zy,
        xy - yx, zx + xz, yz + zy, -xx - yy + zz,
    ]
    let (vals, vecs) = jacobiEigen(N, n: 4)
    var best = 0
    for i in 1..<4 where vals[i] > vals[best] { best = i }
    var q = (0..<4).map { vecs[$0 * 4 + best] }
    let qn = sqrt(q.reduce(0) { $0 + $1 * $1 })
    q = q.map { $0 / qn }
    let (w, x, y, z) = (q[0], q[1], q[2], q[3])
    let R = Mat3(rows: [
        Vec3(1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)),
        Vec3(2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)),
        Vec3(2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)),
    ])
    // 防御约定差异：取 R 与 Rᵀ 中误差更小者
    var e1 = 0.0, e2 = 0.0
    let Rt = R.transpose
    for k in 0..<a.count {
        e1 += simd_length_squared(R * a[k] - b[k])
        e2 += simd_length_squared(Rt * a[k] - b[k])
    }
    return e1 <= e2 ? R : Rt
}

// MARK: - 相机模型（纯旋转）

struct Camera {
    var R: Mat3            // 相机坐标 -> 世界坐标
    var f: Double
    var cx: Double, cy: Double
    let w: Int, h: Int

    init(w: Int, h: Int, f: Double) {
        self.w = w; self.h = h; self.f = f
        cx = Double(w - 1) / 2; cy = Double(h - 1) / 2
        R = matrix_identity_double3x3
    }
    @inline(__always) func ray(_ p: Vec2) -> Vec3 {
        simd_normalize(Vec3((p.x - cx) / f, (p.y - cy) / f, 1))
    }
    @inline(__always) func projectCam(_ c: Vec3) -> Vec2? {
        guard c.z > 1e-9 else { return nil }
        return Vec2(f * c.x / c.z + cx, f * c.y / c.z + cy)
    }
    func contains(_ p: Vec2, margin: Double = 0) -> Bool {
        p.x >= margin && p.y >= margin && p.x <= Double(w - 1) - margin && p.y <= Double(h - 1) - margin
    }
}

/// 一行像素：在线性域乘以曝光增益，再过软肩部曲线（按最大通道压缩，三通道同比例缩放，色相不变），最后编码。
/// P：编码域的 3 个通道（相距 plane 个元素）；g：三个通道的线性增益（各 n 个）；
/// ratio：HDR 时指向亮度比（log2）行，肩部压掉的那份记回去，使 HDR 层不被压缩；否则为 nil。tmp：至少 6n 个 Float。
func applyGainShoulderRow(_ P: UnsafeMutablePointer<Float>, plane: Int, _ g: UnsafePointer<Float>, _ n: Int,
                          ratio: UnsafeMutablePointer<Float>?, tmp: UnsafeMutablePointer<Float>, shoulder useShoulder: Bool = true,
                          protect: UnsafePointer<Float>? = nil, peak: Float = 0) {
    var cnt = Int32(3 * n)
    var e1: Float = 2.4, e2: Float = 1 / 2.4
    let lin = tmp, out = tmp + 3 * n
    for c in 0..<3 { for i in 0..<n { out[c * n + i] = (max(P[c * plane + i], 0) + 0.055) * (1 / 1.055) } }
    vvpowsf(lin, &e1, out, &cnt)
    for c in 0..<3 {
        for i in 0..<n {
            let a = max(P[c * plane + i], 0)
            lin[c * n + i] = (a <= 0.04045 ? a * (1 / 12.92) : lin[c * n + i])
        }
    }
    for i in 0..<n {
        var g0 = g[i], g1 = g[n + i], g2 = g[2 * n + i]
        if let protect, useShoulder, protect[i] + protect[2 * n + i] > 0 {
            // 画布统一抬升：k 按「最强压暗那张原片里的亮度」算（统一后亮度 ÷ 最强压暗），各张相同
            let y = max(lin[i] * g0, max(lin[n + i] * g1, lin[2 * n + i] * g2)) * expf(-protect[n + i])
            // 发光面（e）抬回压得最狠的那张（最亮原片）；其余（墙、屋顶、灯的外圈）按 k 抬回各张的平均
            let k = clipRamp(y)
            var lift = protect[i] * max(0, -protect[n + i]) + protect[2 * n + i] * k * max(0, -protect[3 * n + i])
            // 峰值：y 即最亮原片里的亮度；最亮处抬升量 ÷ 光源比例 = 完全退回（peak = 1/光源比例 − 1）
            lift *= 1 + protect[5 * n + i] * peakRamp(y) * peak
            let f = expf(lift)
            g0 *= f; g1 *= f; g2 *= f
        }
        lin[i] *= g0; lin[n + i] *= g1; lin[2 * n + i] *= g2
    }
    for i in 0..<n {
        let m = max(lin[i], max(lin[n + i], lin[2 * n + i]))
        if useShoulder && m > shoulderKnee {
            let s = (protect != nil ? rangeShoulder(m, logR: protect![4 * n + i]) : shoulder(m)) / m
            lin[i] *= s; lin[n + i] *= s; lin[2 * n + i] *= s
            if let ratio { ratio[i] = max(0, ratio[i] - log2f(s)) }
        }
    }
    vvpowsf(out, &e2, lin, &cnt)
    for c in 0..<3 {
        for i in 0..<n {
            let b = lin[c * n + i]
            P[c * plane + i] = b <= 0.0031308 ? 12.92 * b : 1.055 * out[c * n + i] - 0.055
        }
    }
}

/// 向量化的编码（线性 -> 传递函数编码，负值截为 0），原地处理
func encodeInPlace(_ v: UnsafeMutablePointer<Float>, _ n: Int) {
    parallelChunksMath(n) { r in
        let p = v + r.lowerBound, m = r.count
        let t = UnsafeMutablePointer<Float>.allocate(capacity: m)
        defer { t.deallocate() }
        for i in 0..<m { p[i] = max(p[i], 0) }
        var cnt = Int32(m), e: Float = 1 / 2.4
        vvpowsf(t, &e, p, &cnt)
        for i in 0..<m { let a = p[i]; p[i] = a <= 0.0031308 ? 12.92 * a : 1.055 * t[i] - 0.055 }
    }
}

func parallelChunksMath(_ n: Int, _ body: (Range<Int>) -> Void) {
    let chunk = 1 << 16
    parallelFor((n + chunk - 1) / chunk) { i in body((i * chunk)..<min(n, (i + 1) * chunk)) }
}
