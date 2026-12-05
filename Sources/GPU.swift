import Foundation
import Metal
import simd

// MARK: - GPU 重采样（Metal）
//
// 融合阶段最重的一步是逐像素重采样：投影反算、视差位移、双三次采样、曝光增益与接缝归属。每个输出像素互不相关，
// 交给 GPU 一次算完。Apple 芯片是统一内存，源图与输出缓冲直接由 CPU / GPU 共享，不需要拷贝。
// 没有可用 GPU（或着色器编译失败）时返回 nil，调用方退回 CPU 实现，两者逐像素算法相同（GPU 用单精度）。

/// 一张图的投影参数（与 WarpMap 对应）
struct GPUWarp {
    var rt0: SIMD3<Float>, rt1: SIMD3<Float>, rt2: SIMD3<Float>   // 世界 -> 相机（行）
    var fx: Float, fy: Float, cx: Float, cy: Float
    var w: Int32, h: Int32
    var index: Int32, pad: Int32 = 0

    init(_ m: WarpMap, index: Int) {
        let r = m.Rt
        rt0 = SIMD3(Float(r[0][0]), Float(r[1][0]), Float(r[2][0]))
        rt1 = SIMD3(Float(r[0][1]), Float(r[1][1]), Float(r[2][1]))
        rt2 = SIMD3(Float(r[0][2]), Float(r[1][2]), Float(r[2][2]))
        fx = Float(m.fx); fy = Float(m.fy); cx = Float(m.cx); cy = Float(m.cy)
        w = Int32(m.w); h = Int32(m.h); self.index = Int32(index)
    }
}

/// 重采样参数（与着色器中的 Params 布局一致）
struct GPUResampleParams {
    var ox: Int32, oy: Int32, rw: Int32, rh: Int32      // 图块在画布中的起点与尺寸
    var invScale: Float                                  // 1 / 全景像素每投影单位
    var proj: Int32                                      // 0 平面 1 柱面 2 球面
    var nc: Int32, spl: Int32                            // 通道数、源图平面大小
    var sameGeom: Int32, self_: Int32, nOthers: Int32, hasGain: Int32
    var labelW: Int32, labelX0: Int32, labelY0: Int32    // 接缝归属图（半分辨率）宽度、图块在其中的起点（全分辨率）
    var hasShift: Int32
    var shCanvasX0: Int32, shCanvasY0: Int32, shX0: Int32, shY0: Int32, shW: Int32, shH: Int32, shStep: Int32
    var gainGX: Int32, gainGY: Int32
}

final class GPUResampler {
    static let shared: GPUResampler? = GPUResampler()

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    let pyrDownP: MTLComputePipelineState, pyrUpP: MTLComputePipelineState, accumP: MTLComputePipelineState

    private init?() {
        // 测试用：PANO_NOGPU=1 强制走 CPU，用于逐像素核对两条路径
        if ProcessInfo.processInfo.environment["PANO_NOGPU"] != nil { return nil }
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        do {
            // 关闭快速数学：保持与 CPU 实现相同的运算顺序与精度
            let opt = MTLCompileOptions()
            opt.mathMode = .safe
            let lib = try d.makeLibrary(source: GPUResampler.source + GPUResampler.pyramidSource, options: opt)
            func pso(_ n: String) throws -> MTLComputePipelineState {
                guard let f = lib.makeFunction(name: n) else { throw StitchError.message(L10n.t("缺少着色器 \(n)", "Missing shader \(n)")) }
                return try d.makeComputePipelineState(function: f)
            }
            pipeline = try pso("resample")
            pyrDownP = try pso("pyrDownK"); pyrUpP = try pso("pyrUpK"); accumP = try pso("accumK")
        } catch {
            return nil
        }
        device = d; queue = q
    }

    /// 共享内存缓冲（CPU 直接读写其 contents）
    func buffer(floats n: Int) -> MTLBuffer? {
        device.makeBuffer(length: max(n, 1) * MemoryLayout<Float>.stride, options: .storageModeShared)
    }

    /// 对一个图块执行重采样，同步等待完成
    func run(params: GPUResampleParams, sample: GPUWarp, geom: GPUWarp, others: [GPUWarp],
             src: MTLBuffer, patch: MTLBuffer, valid: MTLBuffer, seam: MTLBuffer,
             labels: UnsafePointer<UInt8>, labelCount: Int,
             shift: DisplacementField?, gain: [Float]) -> Bool {
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
        var p = params, s = sample, g = geom
        var oth = others.isEmpty ? [GPUWarp(WarpMap.dummy, index: -1)] : others
        guard let lab = device.makeBuffer(bytes: labels, length: max(labelCount, 1), options: .storageModeShared) else { return false }
        var sh: [Float] = [0, 0]
        if let shift { sh = [Float](repeating: 0, count: 2 * shift.dx.count); for k in 0..<shift.dx.count { sh[2 * k] = shift.dx[k]; sh[2 * k + 1] = shift.dy[k] } }
        let gn = gain.isEmpty ? [Float](repeating: 0, count: 1) : gain
        enc.setComputePipelineState(pipeline)
        enc.setBytes(&p, length: MemoryLayout<GPUResampleParams>.stride, index: 0)
        enc.setBytes(&s, length: MemoryLayout<GPUWarp>.stride, index: 1)
        enc.setBytes(&g, length: MemoryLayout<GPUWarp>.stride, index: 2)
        oth.withUnsafeMutableBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 3) }
        enc.setBuffer(src, offset: 0, index: 4)
        enc.setBuffer(patch, offset: 0, index: 5)
        enc.setBuffer(valid, offset: 0, index: 6)
        enc.setBuffer(seam, offset: 0, index: 7)
        enc.setBuffer(lab, offset: 0, index: 8)
        guard let shb = device.makeBuffer(bytes: sh, length: sh.count * 4, options: .storageModeShared),
              let gb = device.makeBuffer(bytes: gn, length: gn.count * 4, options: .storageModeShared) else { enc.endEncoding(); return false }
        enc.setBuffer(shb, offset: 0, index: 9)
        enc.setBuffer(gb, offset: 0, index: 10)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        enc.dispatchThreads(MTLSize(width: Int(p.rw), height: Int(p.rh), depth: 1), threadsPerThreadgroup: tg)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Warp { float3 rt0, rt1, rt2; float fx, fy, cx, cy; int w, h; int index, pad; };
    struct Params {
        int ox, oy, rw, rh; float invScale; int proj; int nc, spl;
        int sameGeom, self_, nOthers, hasGain;
        int labelW, labelX0, labelY0;
        int hasShift; int shCanvasX0, shCanvasY0, shX0, shY0, shW, shH, shStep;
        int gainGX, gainGY;
    };

    static float3 inverseProj(int proj, float u, float v) {
        if (proj == 1) return float3(sin(u), v, cos(u));
        if (proj == 2) { float c = cos(v); return float3(sin(u) * c, sin(v), cos(u) * c); }
        return float3(u, v, 1);
    }

    // 世界方向 -> 源图像素；越界返回 false
    static bool project(constant Warp &m, float3 d, thread float2 &p) {
        float3 c = float3(dot(m.rt0, d), dot(m.rt1, d), dot(m.rt2, d));
        if (c.z <= 1e-9) return false;
        float x = m.fx * c.x / c.z + m.cx, y = m.fy * c.y / c.z + m.cy;
        if (x < -0.5 || y < -0.5 || x > float(m.w) - 0.5 || y > float(m.h) - 0.5) return false;
        p = float2(x, y);
        return true;
    }

    static float weightOf(constant Warp &m, float2 p) {
        float dx = min(p.x + 0.5, float(m.w) - 0.5 - p.x) / float(m.w);
        float dy = min(p.y + 0.5, float(m.h) - 0.5 - p.y) / float(m.h);
        return max(dx, 0.0) * max(dy, 0.0);
    }

    static float4 cubicW(float t) {
        return float4(((-0.5 * t + 1) * t - 0.5) * t, ((1.5 * t - 2.5) * t) * t + 1,
                      ((-1.5 * t + 2) * t + 0.5) * t, ((0.5 * t - 0.5) * t) * t);
    }

    constant float KNEE = \(shoulderKnee);
    constant float CLIP_LO = \(clipLo);
    constant int PGX = \(protectGX);
    constant float PEAK_LO = \(peakLo);
    constant float PEAK_HI = \(peakHi);
    constant int PGY = \(protectGY);
    static float tfDec(float a) { return a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4); }
    static float tfEnc(float b) { return b <= 0.0031308 ? 12.92 * b : 1.055 * pow(b, 1.0 / 2.4) - 0.055; }

    kernel void resample(constant Params &P [[buffer(0)]],
                         constant Warp &sm [[buffer(1)]],
                         constant Warp &gi [[buffer(2)]],
                         constant Warp *others [[buffer(3)]],
                         device const float *S [[buffer(4)]],
                         device float *patch [[buffer(5)]],
                         device float *valid [[buffer(6)]],
                         device float *seam [[buffer(7)]],
                         device const uchar *labels [[buffer(8)]],
                         device const float *shift [[buffer(9)]],
                         device const float *gain [[buffer(10)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.rw || y >= P.rh) return;
        int pl = P.rw * P.rh, o = y * P.rw + x;
        float X = float(P.ox + x), Y = float(P.oy + y);
        float3 d = inverseProj(P.proj, X * P.invScale, Y * P.invScale);
        // 视差的局部位移（双线性，网格外为 0）
        if (P.hasShift != 0) {
            float fx = (X - float(P.shCanvasX0)) / float(P.shStep) - float(P.shX0);
            float fy = (Y - float(P.shCanvasY0)) / float(P.shStep) - float(P.shY0);
            if (fx >= 0 && fy >= 0 && fx <= float(P.shW - 1) && fy <= float(P.shH - 1)) {
                int ix = min(int(fx), P.shW - 2), iy = min(int(fy), P.shH - 2);
                if (ix >= 0 && iy >= 0) {
                    float tx = fx - float(ix), ty = fy - float(iy);
                    int i = iy * P.shW + ix;
                    float2 a = mix(float2(shift[2 * i], shift[2 * i + 1]), float2(shift[2 * (i + 1)], shift[2 * (i + 1) + 1]), tx);
                    float2 b = mix(float2(shift[2 * (i + P.shW)], shift[2 * (i + P.shW) + 1]), float2(shift[2 * (i + P.shW + 1)], shift[2 * (i + P.shW + 1) + 1]), tx);
                    float2 dd = mix(a, b, ty);
                    if (dd.x != 0 || dd.y != 0) d = inverseProj(P.proj, (X + dd.x) * P.invScale, (Y + dd.y) * P.invScale);
                }
            }
        }
        float2 p;
        if (!project(sm, d, p)) { valid[o] = 0; seam[o] = 0; return; }
        // 双三次采样（可分离），所有通道共用权重与偏移
        int ix = int(floor(p.x)), iy = int(floor(p.y));
        float4 wx = cubicW(p.x - float(ix)), wy = cubicW(p.y - float(iy));
        int sw = sm.w, sh = sm.h;
        int4 cs = clamp(int4(ix - 1, ix, ix + 1, ix + 2), 0, sw - 1);
        int4 rs = clamp(int4(iy - 1, iy, iy + 1, iy + 2), 0, sh - 1) * sw;
        for (int c = 0; c < P.nc; c++) {
            device const float *b = S + c * P.spl;
            float acc = 0;
            for (int k = 0; k < 4; k++) {
                int ro = rs[k];
                acc += wy[k] * (wx.x * b[ro + cs.x] + wx.y * b[ro + cs.y] + wx.z * b[ro + cs.z] + wx.w * b[ro + cs.w]);
            }
            patch[c * pl + o] = acc;
        }
        valid[o] = 1;
        // 曝光增益（对数网格双线性），在线性域施加到 SDR 三通道
        if (P.hasGain != 0) {
            float u = clamp(p.x / float(sw - 1), 0.0, 1.0) * float(P.gainGX - 1);
            float v = clamp(p.y / float(sh - 1), 0.0, 1.0) * float(P.gainGY - 1);
            int x0 = min(int(u), P.gainGX - 2), y0 = min(int(v), P.gainGY - 2);
            float tx = u - float(x0), ty = v - float(y0);
            int npi = P.gainGX * P.gainGY;
            // 线性域乘以增益，再过共用的软肩部曲线（按最大通道压缩，三通道同比例缩放；与 Stitcher 的 CPU 实现一致）
            float3 lin, lgs;
            for (int c = 0; c < 3; c++) {
                int bi = c * npi + y0 * P.gainGX + x0;
                float a00 = gain[bi], a10 = gain[bi + 1], a01 = gain[bi + P.gainGX], a11 = gain[bi + P.gainGX + 1];
                lgs[c] = (a00 + (a10 - a00) * tx) * (1 - ty) + (a01 + (a11 - a01) * tx) * ty;
                lin[c] = tfDec(max(patch[c * pl + o], 0.0));
            }
            // 高光保留（与 CPU 的 applyGainShoulderRow 一致）：抬升量 = 本张保留网格 × 画布上最强压暗；k 按最强压暗那张原片里的亮度算。
            // gain 布局：3 个增益平面 | 发光面量 PGX×PGY | 非发光面量 PGX×PGY | 峰值资格 PGX×PGY | lW, lH, ls, 低分辨率画布原点 x0, y0 | 最强压暗 lW×lH | 平均压暗 lW×lH | 最大增益 lW×lH | 峰值系数 1（hasGain == 3 时）
            float logR = 10.0;   // hasGain == 2：沿用固定肩部
            if (P.hasGain == 3) {
                {
                    device const float *meta = gain + 3 * npi + 3 * PGX * PGY;
                    int lw = int(meta[0]), lh = int(meta[1]);
                    float ls = meta[2];
                    float lx = clamp((float(P.ox + x) - meta[3] + 0.5) * ls - 0.5, 0.0, float(lw - 1));
                    float ly = clamp((float(P.oy + y) - meta[4] + 0.5) * ls - 0.5, 0.0, float(lh - 1));
                    int gx0 = min(int(lx), lw - 2), gy0 = min(int(ly), lh - 2);
                    float gtx = lx - float(gx0), gty = ly - float(gy0);
                    device const float *gx4 = meta + 5 + 2 * lw * lh + gy0 * lw + gx0;
                    logR = (gx4[0] * (1 - gtx) + gx4[1] * gtx) * (1 - gty) + (gx4[lw] * (1 - gtx) + gx4[lw + 1] * gtx) * gty;
                }
                float pu = clamp(p.x / float(sw - 1), 0.0, 1.0) * float(PGX - 1);
                float pv = clamp(p.y / float(sh - 1), 0.0, 1.0) * float(PGY - 1);
                int px0 = min(int(pu), PGX - 2), py0 = min(int(pv), PGY - 2);
                float ptx = pu - float(px0), pty = pv - float(py0);
                device const float *pg = gain + 3 * npi + py0 * PGX + px0;
                float pe = (pg[0] * (1 - ptx) + pg[1] * ptx) * (1 - pty) + (pg[PGX] * (1 - ptx) + pg[PGX + 1] * ptx) * pty;
                device const float *pn = pg + PGX * PGY;
                float pnv = (pn[0] * (1 - ptx) + pn[1] * ptx) * (1 - pty) + (pn[PGX] * (1 - ptx) + pn[PGX + 1] * ptx) * pty;
                if (pe + pnv > 0) {
                    device const float *meta = gain + 3 * npi + 3 * PGX * PGY;
                    int lw = int(meta[0]), lh = int(meta[1]);
                    float ls = meta[2];
                    float lx = clamp((float(P.ox + x) - meta[3] + 0.5) * ls - 0.5, 0.0, float(lw - 1));
                    float ly = clamp((float(P.oy + y) - meta[4] + 0.5) * ls - 0.5, 0.0, float(lh - 1));
                    int gx0 = min(int(lx), lw - 2), gy0 = min(int(ly), lh - 2);
                    float gtx = lx - float(gx0), gty = ly - float(gy0);
                    device const float *gc = meta + 5 + gy0 * lw + gx0;
                    float gm = (gc[0] * (1 - gtx) + gc[1] * gtx) * (1 - gty) + (gc[lw] * (1 - gtx) + gc[lw + 1] * gtx) * gty;
                    float3 yl = lin * exp(lgs);
                    float t = clamp(1.0 - log2(max(max(yl.x, max(yl.y, yl.z)) * exp(-gm), 1e-6)) / log2(CLIP_LO), 0.0, 1.0);
                    device const float *ga4 = gc + lw * lh;
                    float ga = (ga4[0] * (1 - gtx) + ga4[1] * gtx) * (1 - gty) + (ga4[lw] * (1 - gtx) + ga4[lw + 1] * gtx) * gty;
                    float kr = t * t * (3.0 - 2.0 * t);
                    device const float *pq = pg + 2 * PGX * PGY;
                    float pqv = (pq[0] * (1 - ptx) + pq[1] * ptx) * (1 - pty) + (pq[PGX] * (1 - ptx) + pq[PGX + 1] * ptx) * pty;
                    float y0 = max(yl.x, max(yl.y, yl.z)) * exp(-gm);
                    float pu2 = clamp((y0 - PEAK_LO) / (PEAK_HI - PEAK_LO), 0.0, 1.0);
                    float lift = pe * max(0.0, -gm) + pnv * kr * max(0.0, -ga);
                    float peakK = meta[5 + 3 * lw * lh];   // 1/光源比例 − 1
                    lgs += lift * (1.0 + pqv * pu2 * pu2 * (3.0 - 2.0 * pu2) * peakK);
                }
            }
            lin *= exp(lgs);
            float m = max(lin.x, max(lin.y, lin.z));
            if (P.hasGain >= 2 && m > KNEE) {
                float s;
                if (P.hasGain == 3) {
                    float R = exp(max(logR, 0.0));
                    float a = (R - 1.0) / ((1.0 - KNEE) * max(R - KNEE, 1e-3));
                    s = (KNEE + (m - KNEE) / (1.0 + a * (m - KNEE))) / m;
                } else {
                    s = (KNEE + (1.0 - KNEE) * (1.0 - exp(-(m - KNEE) / (1.0 - KNEE)))) / m;
                }
                lin *= s;
                if (P.nc == 4) patch[3 * pl + o] = max(0.0, patch[3 * pl + o] - log2(s));
            }
            for (int c = 0; c < 3; c++) patch[c * pl + o] = tfEnc(lin[c]);
        }
        // 接缝：优先按内容感知的归属图；归属图像在此像素无效时，退回“离各自边缘最远”
        float2 pg = p;
        if (P.sameGeom == 0 && !project(gi, d, pg)) { seam[o] = 0; return; }
        int lab = int(labels[((P.labelY0 + y) >> 1) * P.labelW + ((P.labelX0 + x) >> 1)]);
        if (lab == P.self_) { seam[o] = 1; return; }
        if (lab != 255) {
            for (int k = 0; k < P.nOthers; k++) {
                if (others[k].index == lab) { float2 q; if (project(others[k], d, q)) { seam[o] = 0; return; } break; }
            }
        }
        float wi = weightOf(gi, pg);
        bool mine = true;
        for (int k = 0; k < P.nOthers; k++) {
            float2 q;
            if (!project(others[k], d, q)) continue;
            float wj = weightOf(others[k], q);
            if (wj > wi || (wj == wi && others[k].index < P.self_)) { mine = false; break; }
        }
        seam[o] = mine ? 1 : 0;
    }
    """
}

extension GPUResampler {
    /// 金字塔着色器：与 Render.swift 中 pyrDown / pyrUp / feed 的逐像素公式与求和顺序一致
    static let pyramidSource = """

    struct PyrP { int w, h, w2, h2, srcPlane, dstPlane; };
    // 二项式 [1 4 6 4 1]/16 下采样（先水平后垂直，边界钳位）；z 为通道
    kernel void pyrDownK(constant PyrP &P [[buffer(0)]], device const float *src [[buffer(1)]], device float *dst [[buffer(2)]],
                         uint3 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y), c = int(gid.z);
        if (x >= P.w2 || y >= P.h2) return;
        device const float *S = src + c * P.srcPlane;
        int cx = 2 * x;
        int x0 = max(cx - 2, 0), x1 = max(cx - 1, 0), x2 = min(cx, P.w - 1), x3 = min(cx + 1, P.w - 1), x4 = min(cx + 2, P.w - 1);
        float hv[5];
        for (int k = 0; k < 5; k++) {
            int r = clamp(2 * y - 2 + k, 0, P.h - 1);
            device const float *row = S + r * P.w;
            hv[k] = (row[x0] + row[x4] + 4 * (row[x1] + row[x3]) + 6 * row[x2]) * (1.0 / 16);
        }
        dst[c * P.dstPlane + y * P.w2 + x] = (hv[0] + hv[4] + 4 * (hv[1] + hv[3]) + 6 * hv[2]) * (1.0 / 16);
    }

    // 上采样 (⌈w/2⌉×⌈h/2⌉) -> (w×h)；w2/h2 为源尺寸
    static float upH(device const float *row, int X, int ws) {
        if ((X & 1) == 0) { int j = X / 2; return (row[max(j - 1, 0)] + 6 * row[j] + row[min(j + 1, ws - 1)]) * 0.125; }
        int j = (X - 1) / 2; return (row[j] + row[min(j + 1, ws - 1)]) * 0.5;
    }
    kernel void pyrUpK(constant PyrP &P [[buffer(0)]], device const float *src [[buffer(1)]], device float *dst [[buffer(2)]],
                       uint3 gid [[thread_position_in_grid]]) {
        int X = int(gid.x), Y = int(gid.y), c = int(gid.z);
        if (X >= P.w || Y >= P.h) return;
        device const float *S = src + c * P.srcPlane;
        int ws = P.w2, hs = P.h2;
        float v;
        if ((Y & 1) == 0) {
            int i = Y / 2;
            v = (upH(S + max(i - 1, 0) * ws, X, ws) + 6 * upH(S + i * ws, X, ws) + upH(S + min(i + 1, hs - 1) * ws, X, ws)) * 0.125;
        } else {
            int i = (Y - 1) / 2;
            v = (upH(S + i * ws, X, ws) + upH(S + min(i + 1, hs - 1) * ws, X, ws)) * 0.5;
        }
        dst[c * P.dstPlane + Y * P.w + X] = v;
    }

    // acc += (G − U)·M（最后一层为 G·M），wsum += M
    struct AccP { int pw, ph, ox, oy, LW, LP, gPlane, c, last; };
    kernel void accumK(constant AccP &P [[buffer(0)]], device const float *G [[buffer(1)]], device const float *U [[buffer(2)]],
                       device const float *M [[buffer(3)]], device float *A [[buffer(4)]], device float *WS [[buffer(5)]],
                       uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.pw || y >= P.ph) return;
        int src = y * P.pw + x, dst = (P.oy + y) * P.LW + P.ox + x;
        float g = G[P.c * P.gPlane + src], m = M[src];
        A[P.c * P.LP + dst] += P.last != 0 ? g * m : (g - U[src]) * m;
        if (P.c == 0) WS[dst] += m;
    }
    """
}

extension WarpMap {
    /// 占位（GPU 端 others 数组不能为空）
    static let dummy = WarpMap(cam: Camera(w: 1, h: 1, f: 1), proj: .planar, scale: 1)
}

/// CPU / GPU 共享的浮点缓冲：有 GPU 时为共享存储的 MTLBuffer，否则为普通堆内存
final class SharedFloats {
    let mtl: MTLBuffer?
    let ptr: UnsafeMutablePointer<Float>
    let count: Int

    init(count: Int, gpu: GPUResampler?) {
        self.count = count
        if let gpu, let b = gpu.buffer(floats: count) {
            mtl = b
            ptr = b.contents().bindMemory(to: Float.self, capacity: max(count, 1))
            ptr.update(repeating: 0, count: max(count, 1))
        } else {
            mtl = nil
            ptr = .allocate(capacity: max(count, 1))
            ptr.initialize(repeating: 0, count: max(count, 1))
        }
    }
    deinit { if mtl == nil { ptr.deallocate() } }
}
