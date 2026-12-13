import Foundation
import CoreImage
import Accelerate

/// Float32 -> IEEE 半精度位模式（vImage，Intel 与 Apple 芯片通用）
func floatToHalf(_ src: [Float]) -> [UInt16] {
    var out = [UInt16](repeating: 0, count: src.count)
    src.withUnsafeBufferPointer { sp in
        out.withUnsafeMutableBufferPointer { dp in
            var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: sp.baseAddress!), height: 1, width: vImagePixelCount(src.count), rowBytes: src.count * 4)
            var d = vImage_Buffer(data: dp.baseAddress!, height: 1, width: vImagePixelCount(src.count), rowBytes: src.count * 2)
            vImageConvert_PlanarFtoPlanar16F(&s, &d, 0)
        }
    }
    return out
}

/// 拼接结果：完整画布（未覆盖区域透明），留在内存中供预览、裁剪与导出
final class StitchResult: @unchecked Sendable {
    let width: Int, height: Int
    let sdr: [[UInt16]]          // Display P3 编码值，16 位
    let hdrRatio: [UInt16]?      // 单通道 HDR/SDR 亮度比（log2，半精度）
    let mask: [UInt8]            // 255 = 有图像
    let properties: [String: Any]
    let sourceURL: URL
    let autoCrop: IRect          // 不透明边界内的默认裁剪
    let previewSDR: CGImage
    let previewHDR: CGImage?
    let previewMask: [Float]     // 预览分辨率下的覆盖率
    let previewW: Int, previewH: Int
    // 预览像素缓冲（预乘 alpha）：手动地平线校正时按列竖直平移后重新生成预览
    let previewSDRBuf: [UInt16]
    let previewHDRBuf: [Float]
    /// 手动地平线校正的每列竖直位移（画布像素，正 = 内容下移）；nil = 没有校正。预览、裁剪求解与导出都用它
    private let shiftLock = NSLock()
    private var _shift: [Float]?
    private var _shiftVersion = 0
    var shift: [Float]? { shiftLock.lock(); defer { shiftLock.unlock() }; return _shift }
    var shiftVersion: Int { shiftLock.lock(); defer { shiftLock.unlock() }; return _shiftVersion }
    private func shiftSnapshot() -> ([Float]?, Int) {
        shiftLock.lock(); defer { shiftLock.unlock() }; return (_shift, _shiftVersion)
    }
    /// 拉地平线曲线时用的低分辨率预览（SDR，预乘 alpha）：宽度不小于 targetW（屏幕上预览实际占的像素），整数倍下采样；拖动时只平移这张小图，点「确定」后才用完整预览与导出几何
    private var lowCache: (k: Int, img: (buf: [UInt16], w: Int, h: Int))?
    func lowPreview(targetW: Int) -> (buf: [UInt16], w: Int, h: Int) {
        let k = max(1, previewW / max(256, targetW))
        if let c = lowCache, c.k == k { return c.img }
        let img = makeLow(k)
        lowCache = (k, img)
        return img
    }
    private func makeLow(_ k: Int) -> (buf: [UInt16], w: Int, h: Int) {
        let lw = max(1, previewW / k), lh = max(1, previewH / k)
        var out = [UInt16](repeating: 0, count: lw * lh * 4)
        let inv = 1 / Float(k * k)
        out.withUnsafeMutableBufferPointer { op in
            let O = op.baseAddress!
            parallelFor(lh) { y in
                for x in 0..<lw {
                    var s = SIMD4<Float>(repeating: 0)
                    for dy in 0..<k { for dx in 0..<k {
                        let i = ((y * k + dy) * self.previewW + x * k + dx) * 4
                        s += SIMD4(Float(self.previewSDRBuf[i]), Float(self.previewSDRBuf[i + 1]), Float(self.previewSDRBuf[i + 2]), Float(self.previewSDRBuf[i + 3]))
                    } }
                    s *= inv
                    let o = (y * lw + x) * 4
                    for c in 0..<4 { O[o + c] = UInt16(min(max(s[c], 0), 65535)) }
                }
            }
        }
        return (out, lw, lh)
    }
    /// 因无法与其他照片连接而被跳过的照片文件名
    var skipped: [String] = []
    /// 本次实际使用的投影（自动模式下为自动选出的那一种）
    var projectionName = ""

    var hasHDR: Bool { hdrRatio != nil }
    var full: IRect { IRect(x0: 0, y0: 0, x1: width, y1: height) }
    /// 旋转校正后的输出画面尺寸（旋转后内容的外接框）；angle = 0 时即原画布
    func frameSize(angle: Double) -> (w: Int, h: Int) {
        CanvasRotation.frameSize(width: width, height: height, angle: angle)
    }
    /// 不透明边界求解器（拖动边、旋转校正时使用），首次用到时才建
    lazy var solver: CropSolver = CropSolver(width: width, height: height, mask: mask)

    /// 不透明边界内的最优裁剪。pins 为被拖动而固定的边（其余边自动取最优）；start 为拖动开始时的裁剪。
    /// 固定的边放不下时返回 nil（调用方保持原裁剪或放开限制）。
    func optimalCrop(angle: Double, pins: CropPins = CropPins(), start: IRect? = nil, minSize: Int = 32) -> IRect? {
        let (sh, ver) = shiftSnapshot()
        if angle == 0 && pins.isEmpty && sh == nil { return autoCrop }
        let fr = frameSize(angle: angle)
        return solver.bestCrop(angle: angle, pins: pins, start: start ?? IRect(x0: 0, y0: 0, x1: fr.w, y1: fr.h), minSize: minSize,
                               shift: sh, shiftVersion: ver)
    }

    init(width: Int, height: Int, sdr: [[UInt16]], hdrRatio: [UInt16]?, mask: [UInt8], properties: [String: Any], sourceURL: URL) {
        self.width = width; self.height = height
        self.sdr = sdr; self.hdrRatio = hdrRatio; self.mask = mask
        self.properties = properties; self.sourceURL = sourceURL
        autoCrop = StitchResult.computeAutoCrop(mask: mask, w: width, h: height)

        // 预览：长边约 3000 px，面积平均下采样，透明区域保留 alpha
        let f = max(1, Int(ceil(Double(max(width, height)) / 3000)))
        let p = StitchResult.render(sdr: sdr, hdrRatio: hdrRatio, mask: mask, width: width,
                                    region: IRect(x0: 0, y0: 0, x1: width / f * f, y1: height / f * f), factor: f)
        previewW = p.w; previewH = p.h
        previewMask = p.coverage
        previewSDR = p.sdr
        previewHDR = p.hdr
        previewSDRBuf = p.sdrBuf
        previewHDRBuf = p.hdrBuf
    }

    /// 按 factor×factor 面积平均渲染画布的一块区域（SDR 16 位、HDR 浮点，均预乘 alpha），生成预览
    private static func render(sdr: [[UInt16]], hdrRatio: [UInt16]?, mask: [UInt8], width: Int, region r: IRect, factor f: Int)
        -> (sdr: CGImage, hdr: CGImage?, coverage: [Float], w: Int, h: Int, sdrBuf: [UInt16], hdrBuf: [Float]) {
        let pw = max(1, r.w / f), ph = max(1, r.h / f)
        var cov = [Float](repeating: 0, count: pw * ph)
        var sdrBuf = [UInt16](repeating: 0, count: pw * ph * 4)
        var hdrBuf: [Float] = hdrRatio != nil ? [Float](repeating: 0, count: pw * ph * 4) : []
        let inv = 1 / Float(f * f)
        cov.withUnsafeMutableBufferPointer { cp in
        sdrBuf.withUnsafeMutableBufferPointer { sp in
        hdrBuf.withUnsafeMutableBufferPointer { hp in
            // 空数组的 baseAddress 不一定为 nil，必须按是否有 HDR 判断
            let C = cp.baseAddress!, S = sp.baseAddress!, Hh = hdrRatio != nil ? hp.baseAddress : nil
            parallelFor(ph) { y in
                for x in 0..<pw {
                    var a: Float = 0, rr: Float = 0, g: Float = 0, b: Float = 0
                    var hr: Float = 0, hg: Float = 0, hb: Float = 0
                    for dy in 0..<f { for dx in 0..<f {
                        let i = (r.y0 + y * f + dy) * width + r.x0 + x * f + dx
                        if mask[i] == 0 { continue }
                        a += 1
                        let s0 = Float(sdr[0][i]), s1 = Float(sdr[1][i]), s2 = Float(sdr[2][i])
                        rr += s0; g += s1; b += s2
                        if let hdrRatio {
                            let ratio = exp2f(max(0, halfToFloat(hdrRatio[i])))
                            let l0 = tfDecode(s0 / 65535), l1 = tfDecode(s1 / 65535), l2 = tfDecode(s2 / 65535)
                            hr += min(max((l0 + hdrOffset) * ratio - hdrOffset, l0), 65504)
                            hg += min(max((l1 + hdrOffset) * ratio - hdrOffset, l1), 65504)
                            hb += min(max((l2 + hdrOffset) * ratio - hdrOffset, l2), 65504)
                        }
                    } }
                    let o = y * pw + x
                    C[o] = a * inv
                    // 预乘 alpha
                    S[o * 4] = UInt16(rr * inv); S[o * 4 + 1] = UInt16(g * inv); S[o * 4 + 2] = UInt16(b * inv)
                    S[o * 4 + 3] = UInt16(a * inv * 65535)
                    if let Hh {
                        Hh[o * 4] = hr * inv; Hh[o * 4 + 1] = hg * inv; Hh[o * 4 + 2] = hb * inv; Hh[o * 4 + 3] = a * inv
                    }
                }
            }
        } } }
        return (makeImage16(sdrBuf, w: pw, h: ph, colorSpace: displayP3, alpha: true)!,
                hdrRatio != nil ? makeImageF(hdrBuf, w: pw, h: ph, colorSpace: linearP3) : nil, cov, pw, ph, sdrBuf, hdrBuf)
    }

    /// 不透明边界内的默认裁剪：在下采样掩码上（单元格须完全被覆盖）按宽度优先求内接矩形
    static func computeAutoCrop(mask: [UInt8], w: Int, h: Int) -> IRect {
        let q = max(1, Int(ceil(Double(max(w, h)) / 2400)))
        let mw = w / q, mh = h / q
        var m = [Bool](repeating: false, count: mw * mh)
        for y in 0..<mh {
            for x in 0..<mw {
                var ok = true
                outer: for dy in 0..<q { for dx in 0..<q where mask[(y * q + dy) * w + x * q + dx] == 0 { ok = false; break outer } }
                m[y * mw + x] = ok
            }
        }
        guard let r = largestRectangle(m, w: mw, h: mh) else { return IRect(x0: 0, y0: 0, x1: w, y1: h) }
        // 回到全分辨率，再按真实掩码向外扩展到不透明边界
        var c = IRect(x0: r.x0 * q, y0: r.y0 * q, x1: min(w, r.x1 * q), y1: min(h, r.y1 * q))
        func colFull(_ x: Int) -> Bool { for y in c.y0..<c.y1 where mask[y * w + x] == 0 { return false }; return true }
        func rowFull(_ y: Int) -> Bool { for x in c.x0..<c.x1 where mask[y * w + x] == 0 { return false }; return true }
        while c.x0 > 0 && colFull(c.x0 - 1) { c.x0 -= 1 }
        while c.x1 < w && colFull(c.x1) { c.x1 += 1 }
        while c.y0 > 0 && rowFull(c.y0 - 1) { c.y0 -= 1 }
        while c.y1 < h && rowFull(c.y1) { c.y1 += 1 }
        return c
    }

    /// 预览坐标下的裁剪框是否包含透明像素
    func cropHasTransparency(_ r: IRect) -> Bool {
        let sx = Double(previewW) / Double(width), sy = Double(previewH) / Double(height)
        let x0 = Int(Double(r.x0) * sx), x1 = min(previewW, Int(ceil(Double(r.x1) * sx)))
        let y0 = Int(Double(r.y0) * sy), y1 = min(previewH, Int(ceil(Double(r.y1) * sy)))
        guard x1 > x0, y1 > y0 else { return false }
        for y in y0..<y1 { for x in x0..<x1 where previewMask[y * previewW + x] < 0.999 {
            // 预览像素部分覆盖时回到全分辨率确认
            let fx0 = max(r.x0, Int(Double(x) / sx)), fx1 = min(r.x1, Int(ceil(Double(x + 1) / sx)))
            let fy0 = max(r.y0, Int(Double(y) / sy)), fy1 = min(r.y1, Int(ceil(Double(y + 1) / sy)))
            for yy in fy0..<max(fy0, fy1) { for xx in fx0..<max(fx0, fx1) where mask[yy * width + xx] == 0 { return true } }
        } }
        return false
    }

    /// 旋转校正后，输出画面中的裁剪框是否包含透明像素：先精确检查一圈边缘，内部按步长抽样
    func cropHasTransparency(_ r: IRect, angle: Double) -> Bool { cropHasTransparency(r, angle: angle, shift: shift) }

    func cropHasTransparency(_ r: IRect, angle: Double, shift: [Float]?) -> Bool {
        if angle == 0 && shift == nil { return cropHasTransparency(r) }
        guard r.w > 0, r.h > 0 else { return false }
        let rot = CanvasRotation(srcW: width, srcH: height, angle: angle, mask: mask, shift: shift)
        if !rot.rowValid(r.y0, r.x0, r.x1) || !rot.rowValid(r.y1 - 1, r.x0, r.x1)
            || !rot.colValid(r.x0, r.y0, r.y1) || !rot.colValid(r.x1 - 1, r.y0, r.y1) { return true }
        let step = max(1, Int(ceil((Double(r.w) * Double(r.h) / 1_500_000).squareRoot())))
        var y = r.y0
        while y < r.y1 {
            var x = r.x0
            while x < r.x1 { if !rot.valid(x, y) { return true }; x += step }
            y += step
        }
        return false
    }

    func defaultExportName(_ f: OutputFormat) -> String { sourceURL.deletingPathExtension().lastPathComponent + L10n.t("_全景.", "_pano.") + f.ext }

    /// 导出裁剪区域为 HEIC：主图 + 半分辨率增益图；包含透明区域时保留 alpha。
    /// tenBit 为 false 时以 8 位输出，量化前加三角分布抖动，避免平滑渐变重新出现台阶
    /// quality 按 JPEG 标定（HEIC 换算见 OutputFormat.encoderQuality）
    /// angle 为旋转校正角（度）：crop 是旋转后输出画面中的矩形，像素按双线性从原画布取样；angle = 0 时与未旋转的导出逐位相同。
    func export(crop r: IRect, angle: Double = 0, to url: URL, format: OutputFormat = .heic, tenBit: Bool, quality: Double, maxTile: Int = 2048,
                isCancelled: () -> Bool = { false }) throws {
        func check() throws { if isCancelled() { throw CancellationError() } }
        let w = r.w, h = r.h
        let sh = shift      // 开始时取一份，导出过程中界面再改曲线也不影响本次结果
        let rotated = angle != 0 || sh != nil
        let rot = CanvasRotation(srcW: width, srcH: height, angle: angle, mask: mask, shift: sh)
        // JPEG 不支持透明：透明处输出为黑色
        let transparent = format == .heic && cropHasTransparency(r, angle: angle, shift: sh)
        let base: CGImage?
        if tenBit && format == .heic {
            // 像素缓冲直接交给 CGImage 持有（释放时 free），不再额外拷贝
            guard let raw = malloc(w * h * 8) else {
                throw StitchError.message(L10n.t("内存不足，无法分配导出缓冲", "Out of memory allocating export buffer"))
            }
            let buf = raw.bindMemory(to: UInt16.self, capacity: w * h * 4)
            parallelFor(h) { y in
                for x in 0..<w {
                    let o = (y * w + x) * 4
                    if rotated {
                        guard let t = rot.tap(r.x0 + x, r.y0 + y) else { buf[o] = 0; buf[o + 1] = 0; buf[o + 2] = 0; buf[o + 3] = 0; continue }
                        buf[o] = UInt16(min(max(t.blend(self.sdr[0]).rounded(), 0), 65535))
                        buf[o + 1] = UInt16(min(max(t.blend(self.sdr[1]).rounded(), 0), 65535))
                        buf[o + 2] = UInt16(min(max(t.blend(self.sdr[2]).rounded(), 0), 65535))
                        buf[o + 3] = 65535
                        continue
                    }
                    let i = (r.y0 + y) * self.width + r.x0 + x
                    let on = self.mask[i] != 0
                    buf[o] = on ? self.sdr[0][i] : 0; buf[o + 1] = on ? self.sdr[1][i] : 0; buf[o + 2] = on ? self.sdr[2][i] : 0
                    buf[o + 3] = on ? 65535 : 0
                }
            }
            base = makeImageOwned(buf, w: w, h: h, colorSpace: displayP3, alpha: transparent, half: false)
        } else {
            guard let raw = malloc(w * h * 4) else {
                throw StitchError.message(L10n.t("内存不足，无法分配导出缓冲", "Out of memory allocating export buffer"))
            }
            let buf = raw.bindMemory(to: UInt8.self, capacity: w * h * 4)
            parallelFor(h) { y in
                for x in 0..<w {
                    let o = (y * w + x) * 4
                    var px = SIMD3<Float>(repeating: 0)
                    if rotated {
                        guard let t = rot.tap(r.x0 + x, r.y0 + y) else { buf[o] = 0; buf[o + 1] = 0; buf[o + 2] = 0; buf[o + 3] = 0; continue }
                        px = SIMD3(t.blend(self.sdr[0]), t.blend(self.sdr[1]), t.blend(self.sdr[2]))
                    } else {
                        let i = (r.y0 + y) * self.width + r.x0 + x
                        guard self.mask[i] != 0 else { buf[o] = 0; buf[o + 1] = 0; buf[o + 2] = 0; buf[o + 3] = 0; continue }
                        px = SIMD3(Float(self.sdr[0][i]), Float(self.sdr[1][i]), Float(self.sdr[2][i]))
                    }
                    for c in 0..<3 {
                        let v = px[c] * (255 / 65535) + ditherTPDF(x: r.x0 + x, y: r.y0 + y, c: c)
                        buf[o + c] = UInt8(min(max(v.rounded(), 0), 255))
                    }
                    buf[o + 3] = 255
                }
            }
            base = makeImage8Owned(buf, w: w, h: h, colorSpace: displayP3, alpha: transparent)
        }
        guard let base else { throw StitchError.message(L10n.t("生成图像失败", "Failed to generate image")) }
        try check()

        // 增益图（半分辨率，2×2 平均，自己生成）：G = log2((HDR + ε) / (SDR + ε))，ε 与合成时的 hdrOffset 相同，
        // 所以 G 就是合成时融合的 HDR/SDR 比值本身，平滑；见 makeISOGainMap。SDR、HDR 都先转线性再平均，纹理处比值不偏。
        var gainAux: [String: Any]?
        if let hdrRatio {
            let w2 = (w + 1) / 2, h2 = (h + 1) / 2
            var G = [Float](repeating: .nan, count: w2 * h2), peak = [Float](repeating: 0, count: w2 * h2)
            G.withUnsafeMutableBufferPointer { gp in peak.withUnsafeMutableBufferPointer { pp in
                let GG = gp.baseAddress!, PK = pp.baseAddress!
                parallelFor(h2) { y in
                    for x in 0..<w2 {
                        var s = SIMD3<Float>(repeating: 0), hv = SIMD3<Float>(repeating: 0)
                        var n: Float = 0
                        for dy in 0..<2 { for dx in 0..<2 {
                            let yy = min(2 * y + dy, h - 1), xx = min(2 * x + dx, w - 1)
                            if rotated {
                                guard let t = rot.tap(r.x0 + xx, r.y0 + yy) else { continue }
                                let sl = SIMD3(tfDecode(t.blend(self.sdr[0]) / 65535), tfDecode(t.blend(self.sdr[1]) / 65535), tfDecode(t.blend(self.sdr[2]) / 65535))
                                let ratio = exp2f(max(0, t.blendHalf(hdrRatio)))
                                s += sl
                                hv += SIMD3(min(max((sl.x + hdrOffset) * ratio - hdrOffset, sl.x), 65504),
                                            min(max((sl.y + hdrOffset) * ratio - hdrOffset, sl.y), 65504),
                                            min(max((sl.z + hdrOffset) * ratio - hdrOffset, sl.z), 65504))
                                n += 1
                                continue
                            }
                            let i = (r.y0 + yy) * self.width + r.x0 + xx
                            guard self.mask[i] != 0 else { continue }
                            let sl = SIMD3(tfDecode(Float(self.sdr[0][i]) / 65535), tfDecode(Float(self.sdr[1][i]) / 65535), tfDecode(Float(self.sdr[2][i]) / 65535))
                            let ratio = exp2f(max(0, halfToFloat(hdrRatio[i])))
                            s += sl
                            hv += SIMD3(min(max((sl.x + hdrOffset) * ratio - hdrOffset, sl.x), 65504),
                                        min(max((sl.y + hdrOffset) * ratio - hdrOffset, sl.y), 65504),
                                        min(max((sl.z + hdrOffset) * ratio - hdrOffset, sl.z), 65504))
                            n += 1
                        } }
                        guard n > 0 else { continue }
                        s /= n; hv /= n
                        // 单通道增益图：用 SDR 最亮的通道算（三个通道的比值相同，取最亮的那个精度最高）
                        let c = s.x >= s.y && s.x >= s.z ? 0 : (s.y >= s.z ? 1 : 2)
                        GG[y * w2 + x] = log2f((hv[c] + hdrOffset) / (max(s[c], 0) + hdrOffset))
                        PK[y * w2 + x] = max(hv.x, max(hv.y, hv.z))
                    }
                }
            } }
            gainAux = makeISOGainMap(G, peak: peak, w: w2, h: h2)
        }

        try check()
        let props = outputProperties(from: properties, width: w, height: h)
        try autoreleasepool {
            try writePanorama(base: base, gainMap: gainAux, properties: props, to: url, quality: format.encoderQuality(quality),
                              format: format, maxTile: maxTile, isCancelled: isCancelled)
        }
    }
}

/// 三角分布抖动（±1 LSB），由坐标哈希决定，结果可复现
@inline(__always) func ditherTPDF(x: Int, y: Int, c: Int) -> Float {
    var z = UInt64(truncatingIfNeeded: x) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(truncatingIfNeeded: y) &* 0xC2B2_AE3D_27D4_EB4F ^ UInt64(c) &* 0x1656_67B1_9E37_79F9
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    z ^= z >> 31
    let a = Float(z & 0xFFFF) / 65536, b = Float((z >> 16) & 0xFFFF) / 65536
    return a + b - 1
}

/// 用已 malloc 的 8 位 RGBA 缓冲创建 CGImage，缓冲随 CGImage 释放
func makeImage8Owned(_ buf: UnsafeMutablePointer<UInt8>, w: Int, h: Int, colorSpace: CGColorSpace, alpha: Bool) -> CGImage? {
    guard let p = CGDataProvider(dataInfo: nil, data: buf, size: w * h * 4, releaseData: { _, data, _ in
        free(UnsafeMutableRawPointer(mutating: data))
    }) else { free(buf); return nil }
    let a: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: a.rawValue), provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

/// 用已 malloc 的 16 位 RGBA 缓冲创建 CGImage，缓冲随 CGImage 释放
func makeImageOwned(_ buf: UnsafeMutablePointer<UInt16>, w: Int, h: Int, colorSpace: CGColorSpace, alpha: Bool, half: Bool) -> CGImage? {
    guard let p = CGDataProvider(dataInfo: nil, data: buf, size: w * h * 8, releaseData: { _, data, _ in
        free(UnsafeMutableRawPointer(mutating: data))
    }) else { free(buf); return nil }
    let a: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
    var info = a.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
    if half { info |= CGBitmapInfo.floatComponents.rawValue }
    return CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: info), provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

@inline(__always) func halfToFloat(_ h: UInt16) -> Float {
    let s = UInt32(h & 0x8000) << 16
    let e = Int((h >> 10) & 0x1f), m = UInt32(h & 0x3ff)
    if e == 0 { let v = Float(m) * (1.0 / 16777216.0); return s != 0 ? -v : v }
    if e == 31 { return Float(bitPattern: s | 0x7f80_0000 | (m << 13)) }
    return Float(bitPattern: s | UInt32(e - 15 + 127) << 23 | (m << 13))
}

func makeImage16(_ buf: [UInt16], w: Int, h: Int, colorSpace: CGColorSpace, alpha: Bool) -> CGImage? {
    let data = buf.withUnsafeBufferPointer { Data(buffer: $0) }
    guard let p = CGDataProvider(data: data as CFData) else { return nil }
    let a: CGImageAlphaInfo = alpha ? .premultipliedLast : .noneSkipLast
    return CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: a.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                   provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

func makeImageF(_ buf: [Float], w: Int, h: Int, colorSpace: CGColorSpace) -> CGImage? {
    let data = buf.withUnsafeBufferPointer { Data(buffer: $0) }
    guard let p = CGDataProvider(data: data as CFData) else { return nil }
    return CGImage(width: w, height: h, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: w * 16, space: colorSpace,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                   provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}


// MARK: - 手动地平线校正

/// 手动地平线校正曲线：沿画布宽度的竖直位移。
/// 锚点的 x 为占画布宽度的比例，v 为位移占画布高度的比例（正 = 内容下移）；锚点之间用保形三次插值（不过冲）。
/// 两端默认为 0；锚点可以拖到最左 / 最右边缘（x = 0 或 1），那一端的位移就由它决定——最边上的照片歪了时，不必再靠曲线拉出尖峰。
/// 位移极小（见 `limit`），每列只做竖直平移：竖直线仍然竖直，只有水平的线（地平线）被弯曲或拉直。
struct HorizonCurve: Equatable {
    struct Anchor: Equatable { var x: Double; var v: Double }
    var anchors: [Anchor] = []

    /// 位移上限（占画布高度）
    static let limit = 0.04
    /// 相邻锚点的最小间距（占画布宽度）
    static let minGap = 0.04

    var isIdentity: Bool { anchors.allSatisfy { abs($0.v) < 1e-7 } }

    /// 靠近两端（边缘区）的位置吸附到边缘
    static let edgeSnap = 0.02
    static func snapEdge(_ x: Double) -> Double { x <= edgeSnap ? 0 : x >= 1 - edgeSnap ? 1 : x }

    /// 在 x 处按下：靠近已有锚点就抓住它，否则在该处新建一个（初值取当前曲线，不改变形状；靠近边缘则落在边缘上）。返回锚点下标与它相对按下点的 x 偏移
    mutating func grab(at x0: Double) -> (index: Int, dx: Double) {
        let x = x0
        var idx = anchors.indices.min { abs(anchors[$0].x - x) < abs(anchors[$1].x - x) }
        if let i = idx, abs(anchors[i].x - x) > HorizonCurve.minGap { idx = nil }
        if idx == nil {
            let sx = HorizonCurve.snapEdge(x)
            anchors.append(.init(x: sx, v: value(sx)))
            anchors.sort { $0.x < $1.x }
            idx = anchors.firstIndex { $0.x == sx }
        }
        let i = idx ?? 0
        return (i, anchors[i].x - x)
    }
    /// 拖动锚点：v 限幅；x 不越过相邻锚点（留 minGap），可以贴到两端（靠近边缘时吸附）
    mutating func move(_ i: Int, x: Double?, v: Double?) {
        guard i < anchors.count else { return }
        if let v { anchors[i].v = min(max(v, -HorizonCurve.limit), HorizonCurve.limit) }
        if let x {
            let lo = i > 0 ? anchors[i - 1].x + HorizonCurve.minGap : 0
            let hi = i + 1 < anchors.count ? anchors[i + 1].x - HorizonCurve.minGap : 1
            if lo <= hi { anchors[i].x = min(max(HorizonCurve.snapEdge(x), lo), hi) }
        }
    }
    /// 去掉离 x 最近的锚点（需在 1.5 个 minGap 内）；返回是否删除
    @discardableResult mutating func removeNearest(to x: Double) -> Bool {
        guard let i = anchors.indices.min(by: { abs(anchors[$0].x - x) < abs(anchors[$1].x - x) }),
              abs(anchors[i].x - x) <= HorizonCurve.minGap * 1.5 else { return false }
        anchors.remove(at: i); return true
    }
    mutating func pruneZero() { anchors.removeAll { abs($0.v) < 1e-5 } }

    func value(_ x: Double) -> Double {
        if anchors.isEmpty { return 0 }
        let a = anchors.sorted { $0.x < $1.x }
        // 两端没有锚点时固定为 0；锚点在边缘（x ≈ 0 / 1）时，那一端取它的值。保证 x 严格递增
        var xs: [Double] = [], ys: [Double] = []
        if a[0].x > 1e-6 { xs.append(0); ys.append(0) }
        for p in a where xs.isEmpty || p.x - xs.last! > 1e-6 { xs.append(p.x); ys.append(p.v) }
        if let l = xs.last, l < 1 - 1e-6 { xs.append(1); ys.append(0) }
        let n = xs.count
        if n < 2 { return 0 }
        let t = min(max(x, xs[0]), xs[n - 1])
        // 区间
        var k = 0
        while k < n - 2 && t > xs[k + 1] { k += 1 }
        // Fritsch–Carlson 斜率
        var h = [Double](repeating: 0, count: n - 1), d = h
        for i in 0..<(n - 1) { h[i] = xs[i + 1] - xs[i]; d[i] = (ys[i + 1] - ys[i]) / h[i] }
        func slope(_ i: Int) -> Double {
            if i == 0 { return d[0] }
            if i == n - 1 { return d[n - 2] }
            if d[i - 1] * d[i] <= 0 { return 0 }
            let w1 = 2 * h[i] + h[i - 1], w2 = h[i] + 2 * h[i - 1]
            return (w1 + w2) / (w1 / d[i - 1] + w2 / d[i])
        }
        let m0 = slope(k), m1 = slope(k + 1)
        let u = (t - xs[k]) / h[k]
        let h00 = (1 + 2 * u) * (1 - u) * (1 - u), h10 = u * (1 - u) * (1 - u), h01 = u * u * (3 - 2 * u), h11 = u * u * (u - 1)
        return h00 * ys[k] + h10 * h[k] * m0 + h01 * ys[k + 1] + h11 * h[k] * m1
    }

    /// 每个画布列的位移（画布像素）；列中心的位置为 (i + 0.5) / width
    func columnShifts(width: Int, height: Int) -> [Float] {
        (0..<width).map { Float(value((Double($0) + 0.5) / Double(width)) * Double(height)) }
    }
}

extension StitchResult {
    /// 低分辨率预览按曲线逐列竖直平移（只含 SDR）：拉曲线时每次拖动都调用，必须很快
    func warpedLow(_ c: HorizonCurve, targetW: Int) -> CGImage? {
        let lp = lowPreview(targetW: targetW)
        let pw = lp.w, ph = lp.h
        let col = (0..<pw).map { Float(c.value((Double($0) + 0.5) / Double(pw)) * Double(ph)) }
        var out = [UInt16](repeating: 0, count: pw * ph * 4)
        out.withUnsafeMutableBufferPointer { op in
            let S = op.baseAddress!
            lp.buf.withUnsafeBufferPointer { ip in
                let I = ip.baseAddress!
                parallelFor(ph) { y in
                    for x in 0..<pw {
                        let yy = Float(y) - col[x]
                        let y0 = Int(floor(yy)), f = yy - Float(y0), y1 = y0 + 1
                        let ok0 = y0 >= 0 && y0 < ph, ok1 = y1 >= 0 && y1 < ph
                        if !ok0 && !ok1 { continue }
                        let o = (y * pw + x) * 4
                        let i0 = ((ok0 ? y0 : y1) * pw + x) * 4, i1 = ((ok1 ? y1 : y0) * pw + x) * 4
                        let w0: Float = ok0 ? 1 - f : 0, w1: Float = ok1 ? f : 0
                        for k in 0..<4 { S[o + k] = UInt16(min(max(Float(I[i0 + k]) * w0 + Float(I[i1 + k]) * w1, 0), 65535)) }
                    }
                }
            }
        }
        return makeImage16(out, w: pw, h: ph, colorSpace: displayP3, alpha: true)
    }

    /// 设置手动地平线校正（nil 或全零 = 取消）。裁剪求解器与导出随之使用新的几何
    func setCurve(_ c: HorizonCurve?) {
        let next = (c != nil && !c!.isIdentity) ? c!.columnShifts(width: width, height: height) : nil
        shiftLock.lock()
        _shift = next
        _shiftVersion += 1
        shiftLock.unlock()
    }

    /// 按曲线把预览逐列竖直平移后重新生成（预览分辨率；双线性，移出的部分透明）
    func warpedPreview(_ c: HorizonCurve) -> (sdr: CGImage, hdr: CGImage?) {
        let pw = previewW, ph = previewH
        let col = (0..<pw).map { Float(c.value((Double($0) + 0.5) / Double(pw)) * Double(ph)) }
        var sdr = [UInt16](repeating: 0, count: pw * ph * 4)
        var hdrOut: [Float] = previewHDR != nil ? [Float](repeating: 0, count: pw * ph * 4) : []
        let hasHDR = previewHDR != nil
        sdr.withUnsafeMutableBufferPointer { sp in hdrOut.withUnsafeMutableBufferPointer { hp in
            let S = sp.baseAddress!, H = hp.baseAddress
            parallelFor(ph) { y in
                for x in 0..<pw {
                    let yy = Float(y) - col[x]
                    let y0 = Int(floor(yy)), f = yy - Float(y0), y1 = y0 + 1
                    let ok0 = y0 >= 0 && y0 < ph, ok1 = y1 >= 0 && y1 < ph
                    if !ok0 && !ok1 { continue }
                    let o = (y * pw + x) * 4
                    let i0 = ((ok0 ? y0 : y1) * pw + x) * 4, i1 = ((ok1 ? y1 : y0) * pw + x) * 4
                    let w0: Float = ok0 ? 1 - f : 0, w1: Float = ok1 ? f : 0
                    for c in 0..<4 {
                        S[o + c] = UInt16(min(max(Float(self.previewSDRBuf[i0 + c]) * w0 + Float(self.previewSDRBuf[i1 + c]) * w1, 0), 65535))
                        if hasHDR, let H { H[o + c] = self.previewHDRBuf[i0 + c] * w0 + self.previewHDRBuf[i1 + c] * w1 }
                    }
                }
            }
        } }
        return (makeImage16(sdr, w: pw, h: ph, colorSpace: displayP3, alpha: true)!,
                hasHDR ? makeImageF(hdrOut, w: pw, h: ph, colorSpace: linearP3) : nil)
    }
}
