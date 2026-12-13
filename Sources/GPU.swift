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
    var hasPre: Int32 = 0, preLutN: Int32 = 0
    var preCx: Float = 0, preCy: Float = 0, preCa: Float = 0, preSa: Float = 0, preXo: Float = 0, preW1: Float = 0, preH1: Float = 0
    var canvasLW: Int32 = 0, canvasLH: Int32 = 0
    var canvasLS: Float = 0, canvasLX0: Float = 0, canvasLY0: Float = 0, peakK: Float = 0
}

final class GPUResampler {
    static let shared: GPUResampler? = GPUResampler()

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    let pyrDownP: MTLComputePipelineState, pyrUpAccumP: MTLComputePipelineState
    let dummyFloatBuf: MTLBuffer

    private init?() {
        // 测试用：PANO_NOGPU=1 强制走 CPU，用于逐像素核对两条路径
        if ProcessInfo.processInfo.environment["PANO_NOGPU"] != nil { return nil }
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        var zero: Float = 0
        guard let dummy = d.makeBuffer(bytes: &zero, length: 4, options: .storageModeShared) else { return nil }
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
            pyrDownP = try pso("pyrDownK"); pyrUpAccumP = try pso("pyrUpAccumK")
        } catch {
            fputs("GPUResampler: Metal shader init failed: \(error)\n", stderr)
            return nil
        }
        device = d; queue = q; dummyFloatBuf = dummy
    }

    /// 共享内存缓冲（CPU 直接读写其 contents）
    func buffer(floats n: Int) -> MTLBuffer? {
        device.makeBuffer(length: max(n, 1) * MemoryLayout<Float>.stride, options: .storageModeShared)
    }

    func buffer(bytes ptr: UnsafeRawPointer, length: Int) -> MTLBuffer? {
        device.makeBuffer(bytes: ptr, length: max(length, 1), options: .storageModeShared)
    }

    /// 对一个图块执行重采样，同步等待完成
    func run(params: GPUResampleParams, sample: GPUWarp, geom: GPUWarp, others: [GPUWarp],
             src: MTLBuffer, patch: MTLBuffer, valid: MTLBuffer, seam: MTLBuffer,
             labelsBuf: MTLBuffer, shift: DisplacementField?, gain: [Float],
             preLutBuf: MTLBuffer, canvasGainsBuf: MTLBuffer) -> Bool {
        autoreleasepool {
            var p = params, s = sample, g = geom
            let oth = others.isEmpty ? [GPUWarp(WarpMap.dummy, index: -1)] : others
            var sh: [Float] = [0, 0]
            if let shift { sh = [Float](repeating: 0, count: 2 * shift.dx.count); for k in 0..<shift.dx.count { sh[2 * k] = shift.dx[k]; sh[2 * k + 1] = shift.dy[k] } }
            let gn = gain.isEmpty ? [Float](repeating: 0, count: 1) : gain
            guard let ob = oth.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
                  let shb = device.makeBuffer(bytes: sh, length: sh.count * 4, options: .storageModeShared),
                  let gb = device.makeBuffer(bytes: gn, length: gn.count * 4, options: .storageModeShared),
                  let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else { return false }
            var ended = false
            defer { if !ended { enc.endEncoding() } }
            enc.setComputePipelineState(pipeline)
            enc.setBytes(&p, length: MemoryLayout<GPUResampleParams>.stride, index: 0)
            enc.setBytes(&s, length: MemoryLayout<GPUWarp>.stride, index: 1)
            enc.setBytes(&g, length: MemoryLayout<GPUWarp>.stride, index: 2)
            enc.setBuffer(ob, offset: 0, index: 3)
            enc.setBuffer(src, offset: 0, index: 4)
            enc.setBuffer(patch, offset: 0, index: 5)
            enc.setBuffer(valid, offset: 0, index: 6)
            enc.setBuffer(seam, offset: 0, index: 7)
            enc.setBuffer(labelsBuf, offset: 0, index: 8)
            enc.setBuffer(shb, offset: 0, index: 9)
            enc.setBuffer(gb, offset: 0, index: 10)
            enc.setBuffer(preLutBuf, offset: 0, index: 11)
            enc.setBuffer(canvasGainsBuf, offset: 0, index: 12)
            let tg = MTLSize(width: 16, height: 16, depth: 1)
            enc.dispatchThreads(MTLSize(width: Int(p.rw), height: Int(p.rh), depth: 1), threadsPerThreadgroup: tg)
            enc.endEncoding()
            ended = true
            cb.commit()
            cb.waitUntilCompleted()
            return cb.status == .completed
        }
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
        int hasPre, preLutN;
        float preCx, preCy, preCa, preSa, preXo, preW1, preH1;
        int canvasLW, canvasLH;
        float canvasLS, canvasLX0, canvasLY0, peakK;
    };

    static float3 inverseProj(int proj, float u, float v) {
        if (proj == 1) return float3(sin(u), v, cos(u));
        if (proj == 2) { float c = cos(v); return float3(sin(u) * c, sin(v), cos(u) * c); }
        return float3(u, v, 1);
    }

    // 世界方向 -> 源图像素；越界返回 false
    static bool project(Warp m, float3 d, thread float2 &p) {
        float3 c = float3(dot(m.rt0, d), dot(m.rt1, d), dot(m.rt2, d));
        if (c.z <= 1e-9) return false;
        float x = m.fx * c.x / c.z + m.cx, y = m.fy * c.y / c.z + m.cy;
        if (x < -0.5 || y < -0.5 || x > float(m.w) - 0.5 || y > float(m.h) - 0.5) return false;
        p = float2(x, y);
        return true;
    }

    static float weightOf(Warp m, float2 p) {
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
                         device const Warp *others [[buffer(3)]],
                         device const float *S [[buffer(4)]],
                         device float *patch [[buffer(5)]],
                         device float *valid [[buffer(6)]],
                         device float *seam [[buffer(7)]],
                         device const ushort *labels [[buffer(8)]],
                         device const float *shift [[buffer(9)]],
                         device const float *gain [[buffer(10)]],
                         device const float *preLut [[buffer(11)]],
                         device const float *canvasGains [[buffer(12)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.rw || y >= P.rh) return;
        int pl = P.rw * P.rh, o = y * P.rw + x;
        float X = float(P.ox + x), Y = float(P.oy + y);
        float sx = X, sy = Y;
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
                    sx += dd.x; sy += dd.y;
                }
            }
        }
        // 渲染前旋转与地平线校正（逆向映射）
        if (P.hasPre != 0) {
            float fx = clamp((sx - P.preXo) / P.preW1, 0.0f, 1.0f) * float(P.preLutN - 1);
            int li = min(int(fx), P.preLutN - 2);
            float lf = fx - float(li);
            float curve = preLut[li] * (1.0f - lf) + preLut[li + 1] * lf;
            float qy = sy - curve * P.preH1;
            float dx = sx - P.preCx, dy = qy - P.preCy;
            sx = P.preCx + P.preCa * dx + P.preSa * dy;
            sy = P.preCy - P.preSa * dx + P.preCa * dy;
        }
        float3 d = inverseProj(P.proj, sx * P.invScale, sy * P.invScale);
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
            float3 lin, lgs;
            for (int c = 0; c < 3; c++) {
                int bi = c * npi + y0 * P.gainGX + x0;
                float a00 = gain[bi], a10 = gain[bi + 1], a01 = gain[bi + P.gainGX], a11 = gain[bi + P.gainGX + 1];
                lgs[c] = (a00 + (a10 - a00) * tx) * (1 - ty) + (a01 + (a11 - a01) * tx) * ty;
                lin[c] = tfDec(max(patch[c * pl + o], 0.0));
            }
            float logR = 10.0;   // hasGain == 2：沿用固定肩部
            if (P.hasGain == 3) {
                int lw = P.canvasLW, lh = P.canvasLH;
                int lpl = lw * lh;
                float ls = P.canvasLS;
                float lx = clamp((float(P.ox + x) - P.canvasLX0 + 0.5) * ls - 0.5, 0.0, float(lw - 1));
                float ly = clamp((float(P.oy + y) - P.canvasLY0 + 0.5) * ls - 0.5, 0.0, float(lh - 1));
                int gx0 = max(0, min(int(lx), max(0, lw - 2))), gy0 = max(0, min(int(ly), max(0, lh - 2)));
                int gx1 = min(gx0 + 1, lw - 1), gy1 = min(gy0 + 1, lh - 1);
                float gtx = lx - float(gx0), gty = ly - float(gy0);
                device const float *gx4 = canvasGains + 2 * lpl;
                logR = (gx4[gy0 * lw + gx0] * (1 - gtx) + gx4[gy0 * lw + gx1] * gtx) * (1 - gty) +
                       (gx4[gy1 * lw + gx0] * (1 - gtx) + gx4[gy1 * lw + gx1] * gtx) * gty;
                float pu = clamp(p.x / float(sw - 1), 0.0, 1.0) * float(PGX - 1);
                float pv = clamp(p.y / float(sh - 1), 0.0, 1.0) * float(PGY - 1);
                int px0 = min(int(pu), PGX - 2), py0 = min(int(pv), PGY - 2);
                float ptx = pu - float(px0), pty = pv - float(py0);
                device const float *pg = gain + 3 * npi + py0 * PGX + px0;
                float pe = (pg[0] * (1 - ptx) + pg[1] * ptx) * (1 - pty) + (pg[PGX] * (1 - ptx) + pg[PGX + 1] * ptx) * pty;
                device const float *pn = pg + PGX * PGY;
                float pnv = (pn[0] * (1 - ptx) + pn[1] * ptx) * (1 - pty) + (pn[PGX] * (1 - ptx) + pn[PGX + 1] * ptx) * pty;
                if (pe + pnv > 0) {
                    device const float *gc = canvasGains;
                    float gm = (gc[gy0 * lw + gx0] * (1 - gtx) + gc[gy0 * lw + gx1] * gtx) * (1 - gty) +
                               (gc[gy1 * lw + gx0] * (1 - gtx) + gc[gy1 * lw + gx1] * gtx) * gty;
                    float3 yl = lin * exp(lgs);
                    float t = clamp(1.0 - log2(max(max(yl.x, max(yl.y, yl.z)) * exp(-gm), 1e-6)) / log2(CLIP_LO), 0.0, 1.0);
                    device const float *ga4 = canvasGains + lpl;
                    float ga = (ga4[gy0 * lw + gx0] * (1 - gtx) + ga4[gy0 * lw + gx1] * gtx) * (1 - gty) +
                               (ga4[gy1 * lw + gx0] * (1 - gtx) + ga4[gy1 * lw + gx1] * gtx) * gty;
                    float kr = t * t * (3.0 - 2.0 * t);
                    device const float *pq = pg + 2 * PGX * PGY;
                    float pqv = (pq[0] * (1 - ptx) + pq[1] * ptx) * (1 - pty) + (pq[PGX] * (1 - ptx) + pq[PGX + 1] * ptx) * pty;
                    float y0 = max(yl.x, max(yl.y, yl.z)) * exp(-gm);
                    float pu2 = clamp((y0 - PEAK_LO) / (PEAK_HI - PEAK_LO), 0.0, 1.0);
                    float lift = pe * max(0.0, -gm) + pnv * kr * max(0.0, -ga);
                    lgs += lift * (1.0 + pqv * pu2 * pu2 * (3.0 - 2.0 * pu2) * P.peakK);
                }
            }
            lin *= exp(lgs);
            float m = max(lin.x, max(lin.y, lin.z));
            if (P.hasGain >= 2 && m > KNEE) {
                float s;
                if (P.hasGain == 3) {
                    float R = exp(clamp(logR, 0.0f, 4.0f));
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
        if (lab != 65535) {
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

    // 上采样 (ws×hs) -> (pw×ph) 并融合累加：acc += (G - up(U))·M（最后一层为 G·M），wsum += M
    static float upH(device const float *row, int X, int ws) {
        if ((X & 1) == 0) { int j = X / 2; return (row[max(j - 1, 0)] + 6 * row[j] + row[min(j + 1, ws - 1)]) * 0.125; }
        int j = (X - 1) / 2; return (row[j] + row[min(j + 1, ws - 1)]) * 0.5;
    }
    struct PyrAccP { int pw, ph, ws, hs, ox, oy, LW, LP, gPlane, uPlane, last; };
    kernel void pyrUpAccumK(constant PyrAccP &P [[buffer(0)]],
                            device const float *G [[buffer(1)]],
                            device const float *U [[buffer(2)]],
                            device const float *M [[buffer(3)]],
                            device float *A [[buffer(4)]],
                            device float *WS [[buffer(5)]],
                            uint3 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y), c = int(gid.z);
        if (x >= P.pw || y >= P.ph) return;
        int src = y * P.pw + x, dst = (P.oy + y) * P.LW + P.ox + x;
        float g = G[c * P.gPlane + src], m = M[src];
        float val;
        if (P.last != 0) {
            val = g;
        } else {
            device const float *S = U + c * P.uPlane;
            int ws = P.ws, hs = P.hs;
            float u;
            if ((y & 1) == 0) {
                int i = y / 2;
                u = (upH(S + max(i - 1, 0) * ws, x, ws) + 6 * upH(S + i * ws, x, ws) + upH(S + min(i + 1, hs - 1) * ws, x, ws)) * 0.125;
            } else {
                int i = (y - 1) / 2;
                u = (upH(S + i * ws, x, ws) + upH(S + min(i + 1, hs - 1) * ws, x, ws)) * 0.5;
            }
            val = g - u;
        }
        A[c * P.LP + dst] += val * m;
        if (c == 0) WS[dst] += m;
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
