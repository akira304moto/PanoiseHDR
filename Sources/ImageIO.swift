import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import CoreVideo

let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

let sharedCIContext = CIContext(options: [
    .workingColorSpace: linearP3,
    .workingFormat: CIFormat.RGBAf,
    .cacheIntermediates: false,
])

/// 导出专用：半精度工作格式，CoreImage 内部的全尺寸中间结果减半（对 8/10 位输出与增益图精度足够）
let exportCIContext = CIContext(options: [
    .workingColorSpace: linearP3,
    .workingFormat: CIFormat.RGBAh,
    .cacheIntermediates: false,
])

enum StitchError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

let supportedExtensions: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "tif", "tiff", "dng", "avif"]

/// 读取图像（已应用方向），hdr=true 时用增益图展开为 HDR
func loadCIImage(_ url: URL, hdr: Bool) throws -> CIImage {
    var o: [CIImageOption: Any] = [.applyOrientationProperty: true]
    if hdr { o[.expandToHDR] = true }
    guard let img = CIImage(contentsOf: url, options: o) else {
        throw StitchError.message(L10n.t("无法读取 \(url.lastPathComponent)", "Could not read \(url.lastPathComponent)"))
    }
    let e = img.extent
    return img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
}

/// 渲染为三通道浮点平面。
/// - sdr 时输出 Display P3 编码值；hdr 时输出扩展线性 Display P3
/// - scale < 1 时先用 Lanczos 缩小（避免混叠）
func renderPlanar(_ image: CIImage, colorSpace: CGColorSpace, scale: Double = 1) throws -> Planar {
    var img = image
    var w = Int(image.extent.width.rounded()), h = Int(image.extent.height.rounded())
    if scale < 0.999 {
        img = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
        w = Int((Double(w) * scale).rounded(.down)); h = Int((Double(h) * scale).rounded(.down))
    }
    let rect = CGRect(x: 0, y: 0, width: w, height: h)
    guard let cg = sharedCIContext.createCGImage(img, from: rect, format: .RGBAf, colorSpace: colorSpace),
          let data = cg.dataProvider?.data as Data? else {
        throw StitchError.message(L10n.t("渲染失败", "Rendering failed"))
    }
    let bpr = cg.bytesPerRow
    var out = Planar(w: w, h: h, c: 3)
    let pl = w * h
    data.withUnsafeBytes { raw in
        let base = raw.baseAddress!
        out.data.withUnsafeMutableBufferPointer { op in
            let o = op.baseAddress!
            parallelFor(h) { y in
                let row = (base + y * bpr).assumingMemoryBound(to: Float.self)
                for x in 0..<w {
                    o[y * w + x] = row[4 * x]
                    o[pl + y * w + x] = row[4 * x + 1]
                    o[2 * pl + y * w + x] = row[4 * x + 2]
                }
            }
        }
    }
    return out
}

/// 是否带有 HDR 增益图（Apple 私有格式或 ISO 21496-1）
func hasGainMap(_ url: URL) -> Bool {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
    for t in [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap] {
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, t) != nil { return true }
    }
    return false
}

/// 原片 EXIF 里的曝光量 log2(曝光时间 × ISO / 光圈²)：同一场景下数值越大 = 手机把画面提得越亮。读不到返回 nil
func exifExposureStops(_ url: URL) -> Double? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let pr = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
          let ex = pr[kCGImagePropertyExifDictionary as String] as? [String: Any],
          let t = ex[kCGImagePropertyExifExposureTime as String] as? Double, t > 0,
          let iso = (ex[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first, iso > 0,
          let f = ex[kCGImagePropertyExifFNumber as String] as? Double, f > 0 else { return nil }
    return log2(t * Double(iso) / (f * f))
}

/// EXIF 亮度值（BrightnessValue，APEX）：越大场景越亮，晴天户外约 10 以上
func exifBrightness(_ url: URL) -> Double? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let pr = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
          let ex = pr[kCGImagePropertyExifDictionary as String] as? [String: Any] else { return nil }
    return ex[kCGImagePropertyExifBrightnessValue as String] as? Double
}

/// 分块渲染（每次 256 行）：body(y0, 行数, 交错 RGBA 指针, 宽) 处理每个分块。rgba 为临时区（按需扩容）
/// scale < 1 时先用 Lanczos 缩小。返回渲染尺寸
@discardableResult
func renderTiles(_ image: CIImage, colorSpace: CGColorSpace, scale: Double = 1, rgba: inout [Float],
                 _ body: (Int, Int, UnsafePointer<Float>, Int) -> Void) -> (w: Int, h: Int) {
    var img = image
    let (w, h) = renderedSize(image, scale: scale)
    if scale < 0.999 {
        img = img.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
    }
    let tileH = 256
    if rgba.count < w * tileH * 4 { rgba = [Float](repeating: 0, count: w * tileH * 4) }
    rgba.withUnsafeMutableBufferPointer { rp in
        let R = rp.baseAddress!
        var y0 = 0
        while y0 < h {
            let th = min(tileH, h - y0)
            // CoreImage 坐标原点在左下；render(toBitmap:) 的行序为自上而下（已验证）
            sharedCIContext.render(img, toBitmap: R, rowBytes: w * 16,
                                   bounds: CGRect(x: 0, y: h - y0 - th, width: w, height: th),
                                   format: .RGBAf, colorSpace: colorSpace)
            body(y0, th, R, w)
            y0 += th
        }
    }
    return (w, h)
}

/// 渲染为 3 个连续平面（平面步长 = w*h）
@discardableResult
func renderInto(_ image: CIImage, colorSpace: CGColorSpace, scale: Double = 1, rgba: inout [Float],
                planes dst: UnsafeMutablePointer<Float>) -> (w: Int, h: Int) {
    let (w, h) = renderedSize(image, scale: scale)
    let pl = w * h
    return renderTiles(image, colorSpace: colorSpace, scale: scale, rgba: &rgba) { y0, th, R, w in
        parallelFor(th) { ty in
            let row = R + ty * w * 4, o = (y0 + ty) * w
            for x in 0..<w {
                dst[o + x] = row[4 * x]
                dst[pl + o + x] = row[4 * x + 1]
                dst[2 * pl + o + x] = row[4 * x + 2]
            }
        }
    }
}

func renderedSize(_ image: CIImage, scale: Double) -> (w: Int, h: Int) {
    let w = Int(image.extent.width.rounded()), h = Int(image.extent.height.rounded())
    return scale < 0.999 ? (Int((Double(w) * scale).rounded(.down)), Int((Double(h) * scale).rounded(.down))) : (w, h)
}

// MARK: - 元数据

struct SourceMeta {
    let properties: [String: Any]
    let focal35: Double?
    let date: Date?
    /// ImageIO 的源文件通道位深；不解码全尺寸图像，也不使用缩略图位深。
    var bitDepth: Int? {
        guard let depth = properties[kCGImagePropertyDepth as String] as? NSNumber,
              depth.intValue > 0 else { return nil }
        return depth.intValue
    }
}

func readMeta(_ url: URL) -> SourceMeta {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else {
        return SourceMeta(properties: [:], focal35: nil, date: nil)
    }
    let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
    var f35: Double?
    if let v = exif?[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber, v.doubleValue > 1 { f35 = v.doubleValue }
    var date: Date?
    if let s = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        date = f.date(from: s)
    }
    return SourceMeta(properties: props, focal35: f35, date: date)
}

/// 生成输出元数据：沿用参考照片的 EXIF/GPS/TIFF/IPTC，更新尺寸与方向，
/// 去掉与原始增益图绑定的 Apple MakerNote（新增益图由系统重新生成）
func outputProperties(from props: [String: Any], width: Int, height: Int) -> [String: Any] {
    var out: [String: Any] = [:]
    let keep = [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary,
                kCGImagePropertyIPTCDictionary, kCGImagePropertyExifAuxDictionary] as [CFString]
    for k in keep { if let v = props[k as String] { out[k as String] = v } }
    if var exif = out[kCGImagePropertyExifDictionary as String] as? [String: Any] {
        exif[kCGImagePropertyExifPixelXDimension as String] = width
        exif[kCGImagePropertyExifPixelYDimension as String] = height
        exif.removeValue(forKey: kCGImagePropertyExifSubjectArea as String)
        exif[kCGImagePropertyExifCompositeImage as String] = 2
        out[kCGImagePropertyExifDictionary as String] = exif
    }
    if var tiff = out[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        out[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    out[kCGImagePropertyOrientation as String] = 1
    return out
}

/// 写出 HEIC：主图（SDR）+ 半分辨率 ISO 21496-1 增益图（与 iPhone 原片结构一致）。
/// - 主图由 ImageIO 编码：16 位输入写成 10 位 HEVC，8 位输入写成 8 位。HEVC 单帧尺寸有上限（level 6.x 约 3560 万像素），
///   大图必须切块。取边长不超过 2048 的最少等大分块：每块约 330 万像素以内，4K 级（Level 5）解码器即可处理，
///   兼容性好；实测编码与解码都比 512（编码器默认）和 4096 更快，文件大小几乎不受分块影响。
/// - 增益图由 CoreImage 依据我们自己的 SDR 与 HDR 计算，基础图保持原样。注意不要对 HDR 图调用 settingAlphaOne
///   或给 CGImage 标注内容余量，否则 CoreImage 会丢失或误判 HDR 余量，生成错误的增益图。
enum OutputFormat: String, CaseIterable, Identifiable {
    case heic = "HEIC", jpeg = "JPEG"
    var id: String { rawValue }
    var ext: String { self == .heic ? "heic" : "jpg" }
    var uti: UTType { self == .heic ? .heic : .jpeg }

    /// 界面上的质量统一按 JPEG 标定：滑块 80 = JPEG 80 的画质，HEIC 换算成画质相同的编码器质量。
    /// 两种编码器的刻度并不相同。下表为端到端实测：6 组拼接结果（未压缩，作参考）各取 2400×1200，
    /// 走真实导出路径（HEIC 10 位 + 增益图、JPEG），解码后比较多尺度 SSIM（亮度），取中值；PSNR、单尺度 SSIM 结论一致。
    /// 同等画质下 HEIC 体积约为 JPEG 的 65%–80%。
    func encoderQuality(_ jpegEquivalent: Double) -> Double {
        guard self == .heic else { return jpegEquivalent }
        let table: [(Double, Double)] = [
            (0.30, 0.18), (0.40, 0.29), (0.50, 0.39), (0.60, 0.45), (0.70, 0.51), (0.80, 0.54), (0.90, 0.56), (0.95, 0.57), (1.0, 0.60),
        ]
        let q = min(max(jpegEquivalent, table[0].0), 1)
        for k in 1..<table.count where q <= table[k].0 {
            let (a, fa) = table[k - 1], (b, fb) = table[k]
            return fa + (q - a) / (b - a) * (fb - fa)
        }
        return 1
    }
}

/// ISO 21496-1 增益图（Apple HDRToneMap 元数据），单通道 8 位。
/// 不再用 Core Image 的 heifRepresentation(hdrImage:) 生成：它把偏移设为 1e-5，暗部像素（SDR≈0、HDR = ε·(比值−1)）的比值高达
/// 数十倍，增益图范围被撑到 6.6 档，8 位只剩 0.026 档一级，HDR 下天空出现一圈圈台阶（SDR 看不到）。原片的范围只有约 1.8 档。
/// 这里：偏移 = hdrOffset（与合成时相同，G 就是融合的比值，平滑）；范围取有效像素 G 的 0.01%–99.99% 分位；量化前加三角抖动。
func makeISOGainMap(_ G: [Float], peak: [Float], w: Int, h: Int) -> [String: Any]? {
    var sample: [Float] = [], ps: [Float] = []
    sample.reserveCapacity(G.count / 5 + 1); ps.reserveCapacity(G.count / 5 + 1)
    var i = 0
    while i < G.count { if G[i].isFinite { sample.append(G[i]); ps.append(peak[i]) }; i += 5 }
    guard !sample.isEmpty else { return nil }
    sample.sort(); ps.sort()
    let q = { (a: [Float], f: Double) -> Float in a[min(a.count - 1, Int(Double(a.count - 1) * f))] }
    let gMin = min(q(sample, 0.0001), 0), gMax = max(q(sample, 0.9999), gMin + 0.05)
    let headroom = max(log2f(max(q(ps, 0.9999), 1)), 0.05)
    let bpr = (w + 63) / 64 * 64
    var bytes = [UInt8](repeating: 0, count: bpr * h)
    let inv = 255 / (gMax - gMin)
    bytes.withUnsafeMutableBufferPointer { bp in
        let B = bp.baseAddress!
        parallelFor(h) { y in
            for x in 0..<w {
                let g = G[y * w + x]
                let v = ((g.isFinite ? g : 0) - gMin) * inv + ditherTPDF(x: x, y: y, c: 7)
                B[y * bpr + x] = UInt8(min(max(v.rounded(), 0), 255))
            }
        }
    }
    let f = { (v: Float) in String(format: "%.6f", v) }
    let xmp = """
    <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
    <rdf:Description rdf:about="" xmlns:HDRToneMap="http://ns.apple.com/HDRToneMap/1.0/">\
    <HDRToneMap:Version>1</HDRToneMap:Version><HDRToneMap:BaseHeadroom>0.000000</HDRToneMap:BaseHeadroom>\
    <HDRToneMap:AlternateHeadroom>\(f(headroom))</HDRToneMap:AlternateHeadroom>\
    <HDRToneMap:ChannelMetadata><rdf:Seq><rdf:li rdf:parseType="Resource">\
    <HDRToneMap:GainMapMin>\(f(gMin))</HDRToneMap:GainMapMin><HDRToneMap:GainMapMax>\(f(gMax))</HDRToneMap:GainMapMax>\
    <HDRToneMap:Gamma>1.000000</HDRToneMap:Gamma><HDRToneMap:BaseOffset>\(f(hdrOffset))</HDRToneMap:BaseOffset>\
    <HDRToneMap:AlternateOffset>\(f(hdrOffset))</HDRToneMap:AlternateOffset></rdf:li></rdf:Seq></HDRToneMap:ChannelMetadata>\
    <HDRToneMap:BaseColorIsWorkingColor>True</HDRToneMap:BaseColorIsWorkingColor></rdf:Description></rdf:RDF></x:xmpmeta>
    """
    guard let md = CGImageMetadataCreateFromXMPData(Data(xmp.utf8) as CFData) else { return nil }
    var aux: [String: Any] = [
        kCGImageAuxiliaryDataInfoData as String: Data(bytes),
        kCGImageAuxiliaryDataInfoDataDescription as String: ["Width": w, "Height": h, "BytesPerRow": bpr, "PixelFormat": Int(kCVPixelFormatType_OneComponent8)] as [String: Any],
        kCGImageAuxiliaryDataInfoMetadata as String: md,
    ]
    if let cs = CGColorSpace(name: CGColorSpace.displayP3_PQ) { aux[kCGImageAuxiliaryDataInfoColorSpace as String] = cs }
    return aux
}

/// JPEG：单个码流可达 65535×65535，主图与增益图各一个码流（MPF 打包），没有分块；只有 8 位、不支持透明
func writePanorama(base: CGImage, gainMap aux: [String: Any]?, properties: [String: Any],
                   to url: URL, quality: Double, format: OutputFormat, maxTile: Int = 2048, isCancelled: () -> Bool = { false }) throws {
    if isCancelled() { throw CancellationError() }   // 增益图计算较慢，之后再查一次
    // ImageIO 会先在目标文件夹建一个点开头的临时文件（.名字.heic-XXXXXX），写完再改名。目标在 iCloud 同步的文件夹里时，
    // iCloud 会给这个点文件打上“隐藏”标记，几秒后标记落到改名后的正式文件上，导出的文件就“消失”了。
    // 所以先写到同一磁盘上 iCloud 管不到的系统临时目录，写完、确认不是隐藏的，再移进目标位置。
    let fm = FileManager.default
    let work = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true))
        ?? fm.temporaryDirectory.appendingPathComponent("PanoiseHDR-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    let staged = work.appendingPathComponent(url.lastPathComponent)
    guard let dest = CGImageDestinationCreateWithURL(staged as CFURL, format.uti.identifier as CFString, 1, nil) else {
        throw StitchError.message(L10n.t("无法创建输出文件", "Could not create output file"))
    }
    func tile(_ n: Int) -> Int { let k = (n + maxTile - 1) / maxTile; return ((n + k - 1) / k + 15) / 16 * 16 }
    var props = properties
    if format == .heic {
        var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        tiff[kCGImagePropertyTIFFTileWidth as String] = tile(base.width)
        tiff[kCGImagePropertyTIFFTileLength as String] = tile(base.height)
        props[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    props[kCGImageDestinationLossyCompressionQuality as String] = quality
    CGImageDestinationAddImage(dest, base, props as CFDictionary)
    if let aux { CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeISOGainMap, aux as CFDictionary) }
    guard CGImageDestinationFinalize(dest) else { throw StitchError.message(L10n.t("写入 \(format.rawValue) 失败", "Failed to write \(format.rawValue)")) }
    exportCIContext.clearCaches()
    ensureVisible(staged)
    if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: staged) } else { try fm.moveItem(at: staged, to: url) }
}

/// 清掉文件的隐藏标记（chflags hidden）。编码已在 iCloud 管不到的临时目录完成，这里在移入前确认一次。
func ensureVisible(_ url: URL) {
    var u = url
    u.removeAllCachedResourceValues()
    if (try? u.resourceValues(forKeys: [.isHiddenKey]))?.isHidden == true {
        var v = URLResourceValues(); v.isHidden = false
        try? u.setResourceValues(v)
    }
}
