import Foundation
import Metal
import CoreImage
import simd
import Accelerate

struct StitchOptions {
    var projection: Projection = .auto
    var scale: Double = 1
    var exposureCompensation = true
    /// 曝光复原：完整去掉手机自动曝光的提亮（暗处保持暗），增益超过 1 的部分由软肩部曲线压回；
    /// 关闭时按默认算法（保留原片大尺度明暗走势 + 高光锚定，不过软肩部）
    var exposureRecovery = false
    var deband = false
    /// 曝光复原的高光保留：光源（灯、LED 楼面）与反射面（被照亮的墙、屋顶）退回压暗量的比例，界面滑块可调
    var lightStrength: Float = highlightStrength
    var surfaceStrength: Float = protectNonEmissive
    /// 节能模式：后台预读队列与任务使用 background QoS，优先调度到能效核心
    var ecoMode = false
}

/// 累计「等用户操作」的时间（确认弱连接、渲染前拼接校正）：耗时统计与日志时间戳都要扣掉它
final class WaitClock: @unchecked Sendable {
    private let lock = NSLock()
    private var total: TimeInterval = 0
    var seconds: TimeInterval { lock.lock(); defer { lock.unlock() }; return total }
    func measure<T>(_ body: () -> T) -> T {
        let t = Date()
        defer { lock.lock(); total += Date().timeIntervalSince(t); lock.unlock() }
        return body()
    }
}

final class Stitcher {
    let urls: [URL]
    let opt: StitchOptions
    let report: (String, Double) -> Void

    /// 是否已被用户停止；在各阶段之间检查，停止时抛出 CancellationError
    var isCancelled: () -> Bool = { false }

    /// 部分照片证据不足、常规与弱连接都接不上时询问是否仍要拼接（参数为将被拼入的照片文件名；会阻塞等待回答）。nil 表示不询问
    var askForce: (([String]) -> Bool)?
    let waitClock: WaitClock

    /// 渲染前的旋转 / 地平线校正：把低分辨率草图交给调用方，阻塞等待用户确定（返回 nil = 取消）。nil 表示不询问
    var askAdjust: ((PreDraft) -> PreAdjust?)?

    init(urls: [URL], options: StitchOptions, waitClock: WaitClock = WaitClock(), report: @escaping (String, Double) -> Void) {
        self.urls = urls; opt = options; self.report = report; self.waitClock = waitClock
    }

    private func checkCancel() throws { if isCancelled() { throw CancellationError() } }

    private struct Frame {
        let url: URL
        let meta: SourceMeta
        let w: Int, h: Int
        var cam: Camera
        let k: Int
        let lowW: Int, lowH: Int
        var lowRGB: [Float]          // 低分辨率线性 RGB（3 个平面）
        var gray: Gray16
        var feats: FeatureSet
        var gainField: [Float] = []   // 每通道平滑增益场（对数域网格）
        var lowRatio: [Float] = []    // 低分辨率 HDR/SDR 亮度比（log2），无增益图时为空
        var ratioField: [Float] = []  // HDR 强度校正场（自然对数网格，取通道 0）
        var protectGrid: [Float] = [] // 高光保留网格（仅曝光复原；见 Exposure.swift highlightProtectGrid）
    }

    private func log(_ s: String, _ p: Double = -1) { report(s, p) }


    /// 读取一张照片：分块流式解码、全分辨率灰度、低分辨率灰度与线性 RGB、特征点
    private func loadFrame(_ url: URL) throws -> Frame {
        let meta = readMeta(url)
        let sdrImg = try loadCIImage(url, hdr: false)
        let (w, h) = renderedSize(sdrImg, scale: 1)
        let diag = sqrt(Double(w * w + h * h))
        let f35 = meta.focal35 ?? 26
        let f = f35 / 43.2666 * diag

        // 全分辨率灰度 + 低分辨率灰度/线性亮度（分块流式渲染，避免分配整张 CGImage 与 3 平面 Float32）
        let pl = w * h
        var g16 = [UInt16](unsafeUninitializedCapacity: pl) { _, count in count = pl }
        let k = max(1, Int(ceil(Double(max(w, h)) / 1600)))
        let lw = w / k, lh = h / k
        var lowGray = [Float](repeating: 0, count: lw * lh)
        var lowRGB = [Float](repeating: 0, count: lw * lh * 3)
        let inv = 1 / Float(k * k)
        let lpl = lw * lh
        var rgba: [Float] = []
        g16.withUnsafeMutableBufferPointer { gp in
            let g = gp.baseAddress!
            lowGray.withUnsafeMutableBufferPointer { lgp in
                lowRGB.withUnsafeMutableBufferPointer { llp in
                    let lg = lgp.baseAddress!, ll = llp.baseAddress!
                    _ = renderTiles(sdrImg, colorSpace: displayP3, scale: 1, rgba: &rgba) { y0, th, R, rw in
                        guard rw == w else { return }
                        parallelFor(th) { ty in
                            let y = y0 + ty
                            let row = R + ty * w * 4
                            let dst = g + y * w
                            for x in 0..<w {
                                let v = lumaR * row[4 * x] + lumaG * row[4 * x + 1] + lumaB * row[4 * x + 2]
                                dst[x] = UInt16(min(max(v, 0), 1) * 65535 + 0.5)
                            }
                        }
                        let ly0 = y0 / k
                        let ly1 = min(lh, (y0 + th + k - 1) / k)
                        if ly0 < ly1 {
                            parallelFor(ly1 - ly0) { li in
                                let ly = ly0 + li
                                let sy0 = max(ly * k, y0)
                                let sy1 = min((ly + 1) * k, y0 + th)
                                for x in 0..<lw {
                                    var a: Float = 0, lr: Float = 0, lgn: Float = 0, lb: Float = 0
                                    for sy in sy0..<sy1 {
                                        let row = R + (sy - y0) * w * 4
                                        for dx in 0..<k {
                                            let q = row + (x * k + dx) * 4
                                            let r = q[0], gg = q[1], bb = q[2]
                                            a += lumaR * r + lumaG * gg + lumaB * bb
                                            lr += tfDecode(r); lgn += tfDecode(gg); lb += tfDecode(bb)
                                        }
                                    }
                                    let o = ly * lw + x
                                    lg[o] += a * inv
                                    ll[o] += lr * inv; ll[lpl + o] += lgn * inv; ll[2 * lpl + o] += lb * inv
                                }
                            }
                        }
                    }
                }
            }
        }
        rgba = []
        let feats = detectFeatures(gray: lowGray, w: lw, h: lh, focalLo: f / Double(k), k: k)

        // 低分辨率 HDR/SDR 亮度比：各张 iPhone 照片的增益图强弱不一，用于在重叠处统一 HDR 强度
        var lowRatio: [Float] = []
        if meta.hasGainMap, let hdrImg = try? loadCIImage(url, hdr: true) {
            var rgba: [Float] = []
            var ratio = [Float](repeating: 0, count: lw * lh)
            var ok = true
            let lpl = lw * lh
            let size = renderTiles(hdrImg, colorSpace: linearP3, scale: 1 / Double(k), rgba: &rgba) { y0, th, R, rw in
                guard rw == lw else { ok = false; return }
                for ty in 0..<th where y0 + ty < lh {
                    for x in 0..<lw {
                        let o = (y0 + ty) * lw + x, q = R + (ty * rw + x) * 4
                        let yh = lumaR * max(q[0], 0) + lumaG * max(q[1], 0) + lumaB * max(q[2], 0)
                        let ys = lumaR * lowRGB[o] + lumaG * lowRGB[lpl + o] + lumaB * lowRGB[2 * lpl + o]
                        ratio[o] = max(0, log2f((yh + 1.0 / 64) / (max(ys, 0) + 1.0 / 64)))
                    }
                }
            }
            if ok && size.w == lw && size.h >= lh { lowRatio = ratio }
        }

        var frame = Frame(url: url, meta: meta, w: w, h: h, cam: Camera(w: w, h: h, f: f), k: k,
                          lowW: lw, lowH: lh, lowRGB: lowRGB, gray: Gray16(w: w, h: h, px: g16), feats: feats)
        frame.lowRatio = lowRatio
        return frame
    }

    /// 渲染前的低分辨率草图：各图按到边缘的距离羽化叠加（不做曝光补偿与接缝优化），只用来看旋转与地平线
    private func makeDraft(frames: [Frame], maps: [WarpMap], boxes: [IRect], bounds: IRect) -> PreDraft {
        let ls = min(1, 3200 / Double(max(bounds.w, bounds.h)))
        let lW = max(1, Int(Double(bounds.w) * ls)), lH = max(1, Int(Double(bounds.h) * ls))
        var out = [UInt16](repeating: 0, count: lW * lH * 4)
        out.withUnsafeMutableBufferPointer { op in
            let O = op.baseAddress!
            parallelFor(lH) { y in
                let Y = Double(bounds.y0) + (Double(y) + 0.5) / ls - 0.5
                for x in 0..<lW {
                    let X = Double(bounds.x0) + (Double(x) + 0.5) / ls - 0.5
                    var acc = SIMD3<Float>(repeating: 0), ws: Float = 0
                    for i in 0..<frames.count {
                        guard X >= Double(boxes[i].x0), X < Double(boxes[i].x1), Y >= Double(boxes[i].y0), Y < Double(boxes[i].y1),
                              let p = maps[i].map(X, Y) else { continue }
                        let f = frames[i]
                        let wgt = Float(maps[i].weight(p)) + 1e-4
                        let px = Float((p.x + 0.5) / Double(f.k) - 0.5), py = Float((p.y + 0.5) / Double(f.k) - 0.5)
                        let fpl = f.lowW * f.lowH
                        f.lowRGB.withUnsafeBufferPointer { lp in
                            for c in 0..<3 { acc[c] += wgt * max(0, sampleBilinear(lp.baseAddress! + c * fpl, f.lowW, f.lowH, px, py)) }
                        }
                        ws += wgt
                    }
                    if ws > 0 {
                        let o = (y * lW + x) * 4
                        for c in 0..<3 { O[o + c] = UInt16(min(max(tfEncode(acc[c] / ws), 0), 1) * 65535) }
                        O[o + 3] = 65535
                    }
                }
            }
        }
        return PreDraft(source: bounds, w: lW, h: lH, scale: ls, buf: out)
    }

    func run() throws -> StitchResult {
        let t0 = Date()
        guard urls.count >= 2 else { throw StitchError.message(L10n.t("至少需要两张照片", "At least 2 photos are required")) }

        // 1. 读取
        // 同时处理 3 张：解码、灰度/低分辨率图、特征检测（限制并发以控制内存）
        var loaded = [Result<Frame, Error>?](repeating: nil, count: urls.count)
        let loadLock = NSLock(), gate = DispatchSemaphore(value: 3)
        var done = 0
        DispatchQueue.concurrentPerform(iterations: urls.count) { n in
            gate.wait(); defer { gate.signal() }
            // CoreImage 对象及时出池；渲染后清空 CIContext 缓存，避免显存/内存累积
            let r = autoreleasepool { Result { try self.loadFrame(urls[n]) } }
            sharedCIContext.clearCaches()
            loadLock.lock(); loaded[n] = r; done += 1; let d = done; loadLock.unlock()
            if case .success(let f) = r {
                log(L10n.t("读取 \(f.url.lastPathComponent)", "Loading \(f.url.lastPathComponent)"), 0.01 + 0.11 * Double(d) / Double(urls.count))
                let focalDesc = f.meta.focal35.map { String(format: "%.0fmm", $0) } ?? L10n.t("未知(按26mm)", "unknown (default 26mm)")
                log(L10n.t("  \(f.w)×\(f.h)，等效焦距 \(focalDesc)，特征点 \(f.feats.count)", "  \(f.w)×\(f.h), eq. focal \(focalDesc), \(f.feats.count) features"))
            }
        }
        var frames = try loaded.map { try $0!.get() }
        loaded = []
        let hasHDR = frames.contains { $0.meta.hasGainMap }
        log(hasHDR ? L10n.t("检测到 HDR 增益图，将保留 HDR", "HDR gain map detected; HDR will be preserved") : L10n.t("未检测到 HDR 增益图，按 SDR 输出", "No HDR gain map detected; outputting SDR"))


        // 2. 两两匹配
        let n = frames.count
        var pairList: [(Int, Int)] = []
        for i in 0..<n { for j in (i + 1)..<n { pairList.append((i, j)) } }
        try checkCancel()
        log(L10n.t("特征匹配（\(pairList.count) 对）", "Matching features (\(pairList.count) pairs)"), 0.13)
        var found: [Int: (PairMatches, Mat3)] = [:]
        // 没达到常规门槛但有 8 个以上一致内点的配对：只在照片分成几组时才作为“弱连接”候选
        var weakFound: [Int: (PairMatches, Mat3)] = [:]
        let lock = NSLock()
        let framesRO = frames
        parallelFor(pairList.count) { pi in
            let (i, j) = pairList[pi]
            let a = framesRO[i], b = framesRO[j]
            let m = matchFeatures(a.feats, b.feats)
            if m.count < 12 { return }
            let pa = m.map { a.feats.pts[$0.0] }, pb = m.map { b.feats.pts[$0.1] }
            let thr = 2.5 * Double(max(a.k, b.k))
            guard let (Q0, _) = ransacRotation(camA: a.cam, camB: b.cam, pa: pa, pb: pb, threshold: thr) else { return }
            // 引导匹配：以候选旋转预测位置，只在附近重新匹配。树叶等重复纹理在全局匹配中内点率往往只有 30%，
            // 真实的相邻配对也会被概率验证拒绝；限定搜索范围后歧义消失，内点率大幅提高
            let g = guidedMatch(a.feats, b.feats, radius: 12 * Double(max(a.k, b.k))) { p in
                guard let q = b.cam.projectCam(Q0 * a.cam.ray(p)), b.cam.contains(q) else { return nil }
                return q
            }
            let ga = g.matches.map { a.feats.pts[$0.0] }, gb = g.matches.map { b.feats.pts[$0.1] }
            guard let (Q, inl) = ransacRotation(camA: a.cam, camB: b.cam, pa: ga, pb: gb, threshold: thr) else { return }
            // 概率验证（Brown & Lowe 的 n_i > 8 + β·n_f）。近处树木在手持转动时有视差、还会随风摆动，
            // 天然不符合纯旋转模型，重叠区内大量匹配“正确但不一致”，β 取 0.15 而非 0.3；
            // 不重叠的图像在引导匹配后几乎不可能凑出 15 个一致内点，偶发误配再由平差后的一致性检查剔除
            let pm = PairMatches(i: i, j: j, pi: inl.map { ga[$0] }, pj: inl.map { gb[$0] })
            if Double(inl.count) < max(15, 8 + 0.15 * Double(ga.count)) {
                if inl.count >= 6 { lock.lock(); weakFound[pi] = (pm, Q); lock.unlock() }
                return
            }
            lock.lock(); found[pi] = (pm, Q); lock.unlock()
        }
        // 弱连接：日落云层、海面这类素材，候选匹配很多但云在飘、浪在动，一致比例低，常规门槛（随候选数升高）会把
        // 真实相邻的照片拒掉。只在照片被分成几组时启用：按内点数从多到少，把能连起不同组的候选接回去，
        // 且须满足 ① 旋转角不超过常规配对的 1.6 倍 ② 内点分散在至少 3 个格子（排除成团的重复纹理误配）
        // ③ 文件名相邻，或内点 ≥ 12
        if !weakFound.isEmpty {
            var comp = Array(0..<n)
            func find(_ x: Int) -> Int { var x = x; while comp[x] != x { comp[x] = comp[comp[x]]; x = comp[x] }; return x }
            for v in found.values { comp[find(v.0.i)] = find(v.0.j) }
            func angle(_ Q: Mat3) -> Double { acos(min(1, max(-1, (Q[0][0] + Q[1][1] + Q[2][2] - 1) / 2))) }
            let strongMax = found.values.map { angle($0.1) }.max() ?? 0
            let maxAngle = strongMax > 0 ? strongMax * 1.6 : 1.0
            let order = weakFound.keys.sorted { a, b in
                let ca = weakFound[a]!.0.pi.count, cb = weakFound[b]!.0.pi.count
                return ca != cb ? ca > cb : a < b
            }
            for key in order {
                let (pm, Q) = weakFound[key]!
                guard find(pm.i) != find(pm.j), pm.pi.count >= 8 else { continue }
                guard pm.j - pm.i == 1 || pm.pi.count >= 12 else { continue }
                guard angle(Q) <= maxAngle else { continue }
                let fw = Double(frames[pm.i].w), fh = Double(frames[pm.i].h)
                var cells = Set<Int>()
                for q in pm.pi { cells.insert(Int(q.y / fh * 6) * 8 + Int(q.x / fw * 8)) }
                guard cells.count >= 3 else { continue }
                found[key] = (pm, Q)
                weakFound[key] = nil
                comp[find(pm.i)] = find(pm.j)
                log(L10n.t("  \(pm.i + 1)↔\(pm.j + 1)：\(pm.pi.count) 个内点（弱连接：低于常规门槛，旋转与分布一致，已接受）", "  \(pm.i + 1)↔\(pm.j + 1): \(pm.pi.count) inliers (weak link accepted: consistent rotation & distribution)"))
            }
        }
        // 仍有照片接不上、但存在证据更弱的候选（≥ 6 个内点，未通过旋转 / 分布 / 顺序检查）：渲染之前询问用户是否强行拼接
        if let askForce, !weakFound.isEmpty, !found.isEmpty {
            var comp = Array(0..<n)
            func find(_ x: Int) -> Int { var x = x; while comp[x] != x { comp[x] = comp[comp[x]]; x = comp[x] }; return x }
            var deg = [Int](repeating: 0, count: n)
            for v in found.values { comp[find(v.0.i)] = find(v.0.j); deg[v.0.i] += v.0.pi.count; deg[v.0.j] += v.0.pi.count }
            var mainNode = 0
            for i in 0..<n where deg[i] > deg[mainNode] { mainNode = i }
            let before = Set((0..<n).filter { find($0) == find(mainNode) })
            let order = weakFound.keys.sorted { a, b in
                let ca = weakFound[a]!.0.pi.count, cb = weakFound[b]!.0.pi.count
                return ca != cb ? ca > cb : a < b
            }
            var forced: [Int] = []
            for key in order {
                let pm = weakFound[key]!.0
                guard find(pm.i) != find(pm.j) else { continue }
                comp[find(pm.i)] = find(pm.j)
                forced.append(key)
            }
            let added = (0..<n).filter { find($0) == find(mainNode) && !before.contains($0) }
            if !added.isEmpty {
                let names = added.map { frames[$0].url.lastPathComponent }
                log(L10n.t("部分照片证据不足，等待确认：" + names.joined(separator: "、"), "Insufficient match evidence, awaiting confirmation: " + names.joined(separator: ", ")), 0.15)
                if waitClock.measure({ askForce(names) }) {
                    for key in forced {
                        let pm = weakFound[key]!.0
                        found[key] = weakFound[key]!
                        log(L10n.t("  \(pm.i + 1)↔\(pm.j + 1)：\(pm.pi.count) 个内点（强制连接：证据不足，按你的选择拼接）", "  \(pm.i + 1)↔\(pm.j + 1): \(pm.pi.count) inliers (forced link per user choice)"))
                    }
                }
                try checkCancel()
            }
        }
        var pairs = found.keys.sorted().map { found[$0]!.0 }
        let relRot = Dictionary(uniqueKeysWithValues: found.values.map { ("\($0.0.i)-\($0.0.j)", $0.1) })
        for p in pairs { log(L10n.t("  \(p.i + 1)↔\(p.j + 1)：\(p.pi.count) 个内点", "  \(p.i + 1)↔\(p.j + 1): \(p.pi.count) inliers")) }
        if pairs.isEmpty { throw StitchError.message(L10n.t("照片之间没有找到可靠的重叠区域", "No reliable overlap found between photos")) }

        // 3. 最大生成树初始化旋转
        var adj = [[(Int, Int)]](repeating: [], count: n)   // (邻居, 内点数)
        for p in pairs { adj[p.i].append((p.j, p.pi.count)); adj[p.j].append((p.i, p.pi.count)) }
        var root = 0
        for i in 0..<n where adj[i].reduce(0, { $0 + $1.1 }) > adj[root].reduce(0, { $0 + $1.1 }) { root = i }
        var inTree = [Bool](repeating: false, count: n)
        inTree[root] = true
        while true {
            var best: (Int, Int, Int)? = nil   // (from, to, weight)
            for i in 0..<n where inTree[i] {
                for (j, wgt) in adj[i] where !inTree[j] && wgt > (best?.2 ?? 0) { best = (i, j, wgt) }
            }
            guard let (i, j, _) = best else { break }
            // rayJ = Q rayI，且 R_jᵀ R_i = Q  ->  R_j = R_i Qᵀ
            let Q = i < j ? relRot["\(i)-\(j)"]! : relRot["\(j)-\(i)"]!.transpose
            frames[j].cam.R = frames[i].cam.R * Q.transpose
            inTree[j] = true
        }
        let dropped = (0..<n).filter { !inTree[$0] }
        let skippedNames = dropped.map { frames[$0].url.lastPathComponent }
        if !dropped.isEmpty {
            log(L10n.t("⚠️ 以下照片与其他照片无法连接，已跳过：" + dropped.map { frames[$0].url.lastPathComponent }.joined(separator: "、"), "⚠️ Skipped disconnected photos: " + dropped.map { frames[$0].url.lastPathComponent }.joined(separator: ", ")))
        }
        // 重新编号，只保留连通的照片
        let keepIdx = (0..<n).filter { inTree[$0] }
        var remap = [Int](repeating: -1, count: n)
        for (a, b) in keepIdx.enumerated() { remap[b] = a }
        frames = keepIdx.map { frames[$0] }
        root = remap[root]
        pairs = pairs.compactMap { p in
            guard remap[p.i] >= 0, remap[p.j] >= 0 else { return nil }
            return PairMatches(i: remap[p.i], j: remap[p.j], pi: p.pi, pj: p.pj)
        }
        if frames.count < 2 { throw StitchError.message(L10n.t("可拼接的照片不足两张", "Fewer than 2 stitchable photos remain")) }

        // 焦距分组：同一镜头、同一尺寸共享焦距
        var groupKeys: [String: Int] = [:]
        var focalGroup: [Int] = []
        var focalPrior: [Double] = []
        for f in frames {
            let key = "\(f.meta.focal35 ?? 0)-\(max(f.w, f.h))x\(min(f.w, f.h))"
            if let g = groupKeys[key] { focalGroup.append(g) } else {
                groupKeys[key] = focalPrior.count; focalGroup.append(focalPrior.count); focalPrior.append(f.cam.f)
            }
        }

        // 4. 光束法平差 + 全分辨率精化
        var cams = frames.map { $0.cam }
        try checkCancel()
        log(L10n.t("光束法平差", "Bundle adjustment"), 0.16)
        var ba = bundleAdjust(cams: &cams, focalGroup: focalGroup, focalPrior: focalPrior, root: root, pairs: pairs, huber: 3)
        log(String(format: L10n.t("  初始误差 RMS %.2f px", "  Initial RMS error %.2f px"), ba.rms))

        // 剔除与全局模型不一致的配对（重复纹理等误匹配）
        pairs = pairs.filter { p in
            let ci = cams[p.i], cj = cams[p.j]
            let M = cj.R.transpose * ci.R
            var ok = 0
            for k in 0..<p.pi.count {
                if let q = cj.projectCam(M * ci.ray(p.pi[k])), simd_length(q - p.pj[k]) < 4 * Double(frames[p.i].k) { ok += 1 }
            }
            let keep = Double(ok) >= 0.5 * Double(p.pi.count)
            if !keep { log(L10n.t("  剔除不一致的配对 \(p.i + 1)↔\(p.j + 1)", "  Removed inconsistent pair \(p.i + 1)↔\(p.j + 1)")) }
            return keep
        }

        // 镜头相对转轴的偏移（视差模型，见 bundleAdjust）
        var lensOffset = Vec2(0, 0)
        for round in 0..<2 {
            try checkCancel()
            log(L10n.t("亚像素精化（第 \(round + 1) 轮）", "Subpixel refinement (pass \(round + 1))"), 0.17 + 0.04 * Double(round))
            let fr = frames, cs = cams, ps = pairs
            var refined = [PairMatches?](repeating: nil, count: ps.count)
            let rlock = NSLock()
            parallelFor(ps.count) { idx in
                let p = ps[idx]
                let A = fr[p.i], B = fr[p.j]
                // 候选点：特征内点 + 重叠区均匀网格
                var cand = p.pi
                let step = Double(max(A.w, A.h)) / 48
                var y = 24.0
                while y < Double(A.h) - 24 {
                    var x = 24.0
                    while x < Double(A.w) - 24 {
                        let q = Vec2(x, y)
                        if let pb = cs[p.j].projectCam(cs[p.j].R.transpose * cs[p.i].R * cs[p.i].ray(q)),
                           cs[p.j].contains(pb, margin: 24) { cand.append(q) }
                        x += step
                    }
                    y += step
                }
                var oi: [Vec2] = [], oj: [Vec2] = []
                for q in cand {
                    if let pb = refineCorrespondence(A: A.gray, B: B.gray, camA: cs[p.i], camB: cs[p.j], pA: q) {
                        oi.append(q); oj.append(pb)
                    }
                }
                // 限制数量，保持均匀
                if oi.count > 900 {
                    let stride = Double(oi.count) / 900
                    var si: [Vec2] = [], sj: [Vec2] = []
                    var t = 0.0
                    while Int(t) < oi.count { si.append(oi[Int(t)]); sj.append(oj[Int(t)]); t += stride }
                    oi = si; oj = sj
                }
                rlock.lock(); refined[idx] = PairMatches(i: p.i, j: p.j, pi: oi, pj: oj); rlock.unlock()
            }
            var newPairs: [PairMatches] = []
            for (idx, r) in refined.enumerated() {
                if let r, r.pi.count >= 12 { newPairs.append(r) } else { newPairs.append(pairs[idx]) }
            }
            pairs = newPairs
            ba = bundleAdjust(cams: &cams, focalGroup: focalGroup, focalPrior: focalPrior, root: root,
                              pairs: pairs, huber: round == 0 ? 1.5 : 1.0, offset: &lensOffset)
            log(String(format: L10n.t("  对应点 %d，误差 RMS %.3f px", "  %d correspondences, RMS %.3f px"), pairs.reduce(0) { $0 + $1.pi.count }, ba.rms))
        }
        log(String(format: L10n.t("  视差模型：镜头偏移方向 (%.2f, %.2f, 1)", "  Parallax model: lens offset (%.2f, %.2f, 1)"), lensOffset.x, lensOffset.y))
        // 精化后释放特征；灰度图留到接缝计算之后
        for i in 0..<frames.count { frames[i].feats = FeatureSet() }
        let fs = cams.map { String(format: "%.0f", $0.f) }
        log(L10n.t("  焦距(px)：", "  Focal length (px): ") + Array(Set(fs)).sorted().joined(separator: ", "))

        // 5. 全景几何
        waveCorrect(&cams)
        let lumas = frames.map { f -> (w: Int, h: Int, k: Int, px: [Float]) in
            let lpl = f.lowW * f.lowH
            var px = [Float](repeating: 0, count: lpl)
            f.lowRGB.withUnsafeBufferPointer { lp in
                for i in 0..<lpl { px[i] = tfEncode(max(0, lumaR * lp[i] + lumaG * lp[lpl + i] + lumaB * lp[2 * lpl + i])) }
            }
            return (f.lowW, f.lowH, f.k, px)
        }
        if let a = levelByVerticals(&cams, lumas: lumas) {
            log(String(format: L10n.t("  按画面竖直线修正水平 %.2f°", "  Leveled via vertical lines: %.2f°"), a))
        }
        for i in 0..<frames.count { frames[i].cam = cams[i] }
        let proj = opt.projection == .auto ? chooseProjection(cams) : opt.projection
        try checkCancel()
        log(L10n.t("投影方式：\(proj.displayName)", "Projection: \(proj.displayName)"))
        let fMedian = cams.map(\.f).sorted()[cams.count / 2]
        let s = fMedian * opt.scale

        var boxes: [IRect] = []
        for c in cams {
            guard let b = angularBounds(c, proj: proj) else {
                throw StitchError.message(L10n.t("视角过大，不适合\(proj.displayName)投影，请改用柱面或球面", "Field of view is too wide for \(proj.displayName) projection; use Cylindrical or Spherical instead"))
            }
            boxes.append(IRect(x0: Int(floor(b.minU * s)) - 2, y0: Int(floor(b.minV * s)) - 2,
                               x1: Int(ceil(b.maxU * s)) + 2, y1: Int(ceil(b.maxV * s)) + 2))
        }
        var bounds = boxes[0]
        for b in boxes { bounds = IRect(x0: min(bounds.x0, b.x0), y0: min(bounds.y0, b.y0), x1: max(bounds.x1, b.x1), y1: max(bounds.y1, b.y1)) }
        if Double(bounds.w) * Double(bounds.h) > 1.5e9 { throw StitchError.message(L10n.t("输出尺寸过大（\(bounds.w)×\(bounds.h)），请降低输出比例", "Output size too large (\(bounds.w)×\(bounds.h)); lower the output scale")) }

        // 渲染前拼接校正：用户在草图上调好旋转与地平线曲线后，并入画布坐标映射（光流、接缝、融合都基于校正后的几何）
        var pre: PreXform? = nil
        if let ask = askAdjust {
            try checkCancel()
            log(L10n.t("生成预览草图，等待旋转与地平线校正", "Generating draft for rotation & horizon adjustment"), 0.25)
            let m0 = cams.map { WarpMap(cam: $0, proj: proj, scale: s) }
            let draft = makeDraft(frames: frames, maps: m0, boxes: boxes, bounds: bounds)
            guard let adj = waitClock.measure({ ask(draft) }) else { throw CancellationError() }
            try checkCancel()
            if adj.angle != 0 || !adj.curve.isIdentity {
                let x = PreXform(source: bounds, angleDeg: adj.angle, curve: adj.curve)
                boxes = boxes.map { x.box($0) }
                bounds = x.bounds
                pre = x
                log(String(format: L10n.t("  渲染前拼接校正：旋转 %+.2f°，地平线曲线 %d 个锚点", "  Pre-render adjustment: rotation %+.2f°, horizon curve %d anchor(s)"), adj.angle, adj.curve.anchors.filter { abs($0.v) > 1e-6 }.count))
            } else {
                log(L10n.t("  渲染前拼接校正：无", "  Pre-render adjustment: none"))
            }
        }
        let preX = pre
        let maps = cams.map { WarpMap(cam: $0, proj: proj, scale: s, pre: preX) }
        // 每张图会与哪些图重叠（用于逐像素接缝判定）
        var overlaps = [[Int]](repeating: [], count: cams.count)
        for i in 0..<cams.count { for j in 0..<cams.count where j != i && !boxes[i].intersect(boxes[j]).isEmpty { overlaps[i].append(j) } }

        // 6. 低分辨率预览：曝光补偿 + 自动裁剪
        try checkCancel()
        log(L10n.t("曝光分析（采样）", "Exposure analysis (sampling)"), 0.26)
        let ls = min(1, 1600 / Double(max(bounds.w, bounds.h)))
        let lW = max(1, Int(Double(bounds.w) * ls)), lH = max(1, Int(Double(bounds.h) * ls))
        // 每张图在低分辨率画布上的线性 RGB 与源图归一化坐标（无效处 r = -1）
        let lpl = lW * lH
        var gX: [Float] = []   // 画布上「覆盖此处各张」的最大对数增益（三通道取大，平滑后）：决定肩部要压缩的范围
        var gA: [Float] = []   // 画布上「覆盖此处各张」的平均对数亮度增益（平滑后），非发光面的抬升量
        var gC: [Float] = []   // 画布上「覆盖此处、压得最狠的那张」的对数亮度增益（平滑后），lW × lH；高光保留的抬升量
        var lowVals = [[Float]](repeating: [], count: cams.count)
        var lowUV = [[Float]](repeating: [], count: cams.count)
        // HDR 强度（2^比值 / 16，线性），三个平面相同，复用增益场求解；无增益图的图为空
        var lowRatioVals = [[Float]](repeating: [], count: cams.count)
        let lowLock = NSLock()
        let framesLow = frames
        parallelFor(cams.count) { i in
            let f = framesLow[i], m = maps[i]
            var v = [Float](repeating: -1, count: lpl * 3)
            var uv = [Float](repeating: 0, count: lpl * 2)
            var rv = f.lowRatio.isEmpty ? [] : [Float](repeating: -1, count: lpl * 3)
            f.lowRGB.withUnsafeBufferPointer { lp in
                let l = lp.baseAddress!
                let fpl = f.lowW * f.lowH
                for y in 0..<lH {
                    let Y = Double(bounds.y0) + (Double(y) + 0.5) / ls - 0.5
                    for x in 0..<lW {
                        let X = Double(bounds.x0) + (Double(x) + 0.5) / ls - 0.5
                        guard let p = m.map(X, Y) else { continue }
                        let px = Float((p.x + 0.5) / Double(f.k) - 0.5), py = Float((p.y + 0.5) / Double(f.k) - 0.5)
                        let t = y * lW + x
                        // 有效性用 -1 表示，采样值必须截到 ≥ 0（JPEG 暗部高饱和色会出现轻微负值）
                        for c in 0..<3 { v[c * lpl + t] = max(0, sampleBilinear(l + c * fpl, f.lowW, f.lowH, px, py)) }
                        uv[2 * t] = Float(p.x / Double(f.w - 1)); uv[2 * t + 1] = Float(p.y / Double(f.h - 1))
                        if !rv.isEmpty {
                            // 除以 16 落入求解器的有效区间（它会跳过 ≥0.9 的“接近剪切”值）；只比较对数差，缩放不影响结果
                            let r = exp2f(f.lowRatio.withUnsafeBufferPointer { sampleBilinear($0.baseAddress!, f.lowW, f.lowH, px, py) }) / 16
                            rv[t] = r; rv[lpl + t] = r; rv[2 * lpl + t] = r
                        }
                    }
                }
            }
            lowLock.lock(); lowVals[i] = v; lowUV[i] = uv; lowRatioVals[i] = rv; lowLock.unlock()
        }
        if opt.exposureCompensation {
            try checkCancel()
            log(L10n.t("曝光分析（求解增益）", "Exposure analysis (solving gains)"), 0.27)
            var fields = solveGainFields(vals: lowVals, uv: lowUV, plane: lpl, count: cams.count)
            // 各张统一到同一曝光、不再退回原片的明暗走势：手机自动曝光把暗处提亮的部分要完整去掉（见 README「曝光匹配」）；
            // 以亮部为基准（接近削顶的亮部增益不超过 1），超过 1 的部分由共用的软肩部曲线压回（见 Exposure.swift）
            // 整体压暗的幅度跟原片曝光参数（EXIF：快门 × ISO / 光圈²）的差异挂钩：手机自动曝光把各张调得忽亮忽暗时才需要整体压回；
            // 曝光本来就锁定的一组（各张曝光量相同）不压暗，免得比原片更暗。读不到 EXIF 时按自动曝光处理
            let stops = frames.map { $0.meta.exposureStops }
            var strength: Float = 1
            var spread = -1.0
            if stops.allSatisfy({ $0 != nil }), let lo = stops.compactMap({ $0 }).min(), let hi = stops.compactMap({ $0 }).max() {
                spread = hi - lo
                strength = Float(min(max((spread - 0.1) / 0.4, 0), 1))
            }
            if spread >= 0 { log(String(format: L10n.t("  原片曝光量差 %.1f 档，压暗强度 %.0f%%", "  Source exposure spread %.1f EV, darkening strength %.0f%%"), spread, strength * 100)) }
            if opt.exposureRecovery {
                // 按 EXIF 补足曝光走势（见 Exposure.swift exifTrend）。系数 0.7 由第 13 组（自动曝光）对第 14 组（同一场景锁定曝光）标定。
                // 明亮的白天（各张 BV 最大值 ≥ 10.5）不做：手机在强光下的色调映射本来就压缩了这部分，补足后画面整体发灰（第 3 组）。
                let bvs = frames.compactMap { $0.meta.brightness }
                let day: Float = bvs.count == frames.count ? Float(min(max(10.5 - (bvs.max() ?? 0), 0), 1)) : 0
                // 各张 EXIF 曝光量差 1 档以下不补（第 7 组 0.9 档：补了左侧天空偏暗），1.8 档以上补满（第 12、13 组）
                let sp = Float(min(max((spread - 1.0) / 0.8, 0), 1))
                let a = 0.7 * sp * sp * (3 - 2 * sp) * day
                if a > 0, spread >= 0 {
                    let camsE = cams
                    let st = stops.map { $0 ?? 0 }
                    let span = exifTrend(&fields, vals: lowVals, uv: lowUV, w: lW, h: lH, stops: st, alpha: a) { i, u, v in
                        let c = camsE[i]
                        guard let q = proj.forward(c.R * c.ray(Vec2(Double(u) * Double(c.w - 1), Double(v) * Double(c.h - 1)))) else { return nil }
                        var cp = Vec2(q.x * s, q.y * s)
                        if let preX { cp = preX.forward(cp) }
                        return (Float((cp.x - Double(bounds.x0) + 0.5) * ls - 0.5), Float((cp.y - Double(bounds.y0) + 0.5) * ls - 0.5))
                    }
                    if span > 0.05 { log(String(format: L10n.t("  曝光走势按 EXIF 补足：画布上最多 %.1f 档", "  EXIF exposure trend restored: up to %.1f EV across canvas"), span)) }
                }
                let gauge = gaugeToHighlights(&fields, vals: lowVals, uv: lowUV, plane: lpl, strength: strength)
                if gauge < 0.999 { log(String(format: L10n.t("  曝光基准：整体 ×%.2f（以亮部为准）", "  Exposure anchor: ×%.2f overall (highlight-referenced)"), gauge)) }
            } else {
                // 默认算法：大尺度保留原片的明暗走势，再以高光为基准平移
                let camsE = cams
                let range = relaxExposure(&fields, vals: lowVals, uv: lowUV, w: lW, h: lH, strength: 0.8) { i, u, v in
                    let c = camsE[i]
                    guard let q = proj.forward(c.R * c.ray(Vec2(Double(u) * Double(c.w - 1), Double(v) * Double(c.h - 1)))) else { return nil }
                    var cp = Vec2(q.x * s, q.y * s)
                    if let preX { cp = preX.forward(cp) }
                    return (Float((cp.x - Double(bounds.x0) + 0.5) * ls - 0.5), Float((cp.y - Double(bounds.y0) + 0.5) * ls - 0.5))
                }
                if range > 1.05 { log(String(format: L10n.t("  保留原片明暗走势：大尺度最多回调 %.1f 档", "  Preserved tonal gradient: up to %.1f EV large-scale relaxation"), log2(range))) }
                let anchor = anchorHighlights(&fields, vals: lowVals, uv: lowUV, plane: lpl, strength: strength)
                if anchor < 0.999 { log(String(format: L10n.t("  高光锚定：整体 ×%.2f，保持亮部不过曝", "  Highlight anchor: ×%.2f overall to prevent clipping"), anchor)) }
            }
            for i in 0..<frames.count { frames[i].gainField = fields[i] }
            if opt.exposureRecovery {
                for i in 0..<frames.count { frames[i].protectGrid = highlightProtectGrid(lowRGB: frames[i].lowRGB, w: frames[i].lowW, h: frames[i].lowH, ratio: frames[i].lowRatio.isEmpty ? nil : frames[i].lowRatio,
                                                                                         light: opt.lightStrength, surface: opt.surfaceStrength) }
                // 抬升量在画布上统一：同一位置所有照片都抬回「覆盖此处、压得最狠的那张」被压掉的量，重叠处各张一致。
                // 按各张自己的压暗量退回时，各张的灯、LED 屏退回到各自原片的亮度（相差 1–2 档），融合后叠出虚影（第 2 组最高楼）。
                // 抬回最狠的那张 = 恢复到曝光最亮的那张原片里的样子，红色 LED 在那张里最亮最饱和
                gC = [Float](repeating: 0, count: lpl)
                gA = [Float](repeating: 0, count: lpl)
                gX = [Float](repeating: 0, count: lpl)
                var cov = [Float](repeating: 0, count: lpl)
                for t in 0..<lpl {
                    var gmin: Float = .infinity, gsum: Float = 0, gn: Float = 0, gmax: Float = -.infinity
                    for i in 0..<frames.count where !frames[i].gainField.isEmpty && lowVals[i][t] >= 0 {
                        let u = lowUV[i][2 * t], v = lowUV[i][2 * t + 1]
                        let g = logGainAt(frames[i].gainField, u: u, v: v)
                        let gl = lumaR * g.x + lumaG * g.y + lumaB * g.z
                        gmin = min(gmin, gl); gsum += gl; gn += 1; gmax = max(gmax, max(g.x, max(g.y, g.z)))
                    }
                    if gmin.isFinite { gC[t] = gmin; gA[t] = gsum / gn; gX[t] = gmax; cov[t] = 1 }
                }
                // 最强压暗在照片覆盖范围的边界处跳变，平滑后再用（否则海面、天空出现按照片边界的方块）。
                // 只在有照片覆盖的格子之间平均（归一化卷积）：未覆盖处按 0 混进来，会把画布边缘附近的抬升量冲淡（第 2 组最高楼在画面右上角，红色因此偏暗）
                let sg = Float(max(lW, lH)) / 64
                let bg = gaussianBlur(gC, w: lW, h: lH, sigma: sg), bw = gaussianBlur(cov, w: lW, h: lH, sigma: sg)
                let ba = gaussianBlur(gA, w: lW, h: lH, sigma: sg)
                // 最大增益先做局部取大（半径约 σ）再平滑，避免平滑把局部的高增益摊薄、肩部压缩不够而过曝；平滑前用覆盖掩码裁剪，避免边界外推爆炸
                let rx = max(1, Int(sg.rounded()))
                var dx = rankFilter(gX, w: lW, h: lH, rx: rx, ry: rx, isMin: false)
                for t in 0..<lpl { dx[t] *= cov[t] }
                let bx = gaussianBlur(dx, w: lW, h: lH, sigma: sg)
                for t in 0..<lpl {
                    gC[t] = bw[t] > 1e-4 ? bg[t] / bw[t] : 0
                    gA[t] = bw[t] > 1e-4 ? ba[t] / bw[t] : 0
                    gX[t] = bw[t] > 1e-4 ? min(max(bx[t] / bw[t], 0), 4.0) : 0
                }
                let pm = frames.map { $0.protectGrid.reduce(0, +) / Float($0.protectGrid.count) }
                log(String(format: L10n.t("  高光保留：各张平均 %.2f", "  Highlight preservation: mean %.2f"), pm.reduce(0, +) / Float(max(pm.count, 1))))
            }
            let desc = fields.map { f -> String in
                let n = f.count
                let mean = f.reduce(0, +) / Float(max(n, 1))
                return String(format: "%.2f", expf(mean))
            }
            log(L10n.t("  平均曝光增益：", "  Mean exposure gain: ") + desc.joined(separator: " "))
        }
        // HDR 强度统一：各张 iPhone 照片的增益图强弱不一（同一处景物，一张提亮 1.7 倍、另一张只提亮 1.05 倍），
        // 直接融合会让整幅 HDR 忽强忽弱。与曝光补偿同样的方法，求每张图的平滑校正场，使重叠处 HDR/SDR 比值一致
        if hasHDR && lowRatioVals.allSatisfy({ !$0.isEmpty }) {
            log(L10n.t("曝光分析（HDR 强度）", "Exposure analysis (HDR headroom)"), 0.32)
            let rf = solveGainFields(vals: lowRatioVals, uv: lowUV, plane: lpl, count: cams.count, singleChannel: true)
            for i in 0..<frames.count { frames[i].ratioField = rf[i] }
            let desc = rf.map { f -> String in
                let n = f.count / 3
                return String(format: "%.2f", exp2f(f[0..<n].reduce(0, +) / Float(max(n, 1)) / logf(2)))
            }
            log(L10n.t("  HDR 强度校正：", "  HDR headroom correction: ") + desc.joined(separator: " "))
        }
        lowRatioVals = []

        let canvas = bounds
        lowVals = []; lowUV = []

        // 视差的局部对齐：用低分辨率图（约 1/k）计算重叠区光流，网格步长与之相当
        try checkCancel()
        log(L10n.t("局部对齐（视差）", "Local alignment (parallax)"), 0.34)
        let framesFlow = frames
        let flowStep = max(1, Int((Double(frames.map(\.k).max() ?? 1) * opt.scale).rounded()))
        var fields = computeDisplacementFields(maps: maps, boxes: boxes, canvas: canvas, step: flowStep,
                                               progress: { f in self.log("", 0.34 + 0.18 * f) }) { i, X, Y in
            let f = framesFlow[i]
            guard let p = maps[i].map(X, Y) else { return nil }
            let px = Float((p.x + 0.5) / Double(f.k) - 0.5), py = Float((p.y + 0.5) / Double(f.k) - 0.5)
            guard px >= 1, py >= 1, px <= Float(f.lowW - 2), py <= Float(f.lowH - 2) else { return nil }
            let lpl = f.lowW * f.lowH
            var rgb = SIMD3<Float>(repeating: 0)
            f.lowRGB.withUnsafeBufferPointer { lp in
                for c in 0..<3 { rgb[c] = max(0, sampleBilinear(lp.baseAddress! + c * lpl, f.lowW, f.lowH, px, py)) }
            }
            if !f.gainField.isEmpty {
                let g = logGainAt(f.gainField, u: Float(p.x / Double(f.w - 1)), v: Float(p.y / Double(f.h - 1)))
                rgb *= SIMD3(expf(g.x), expf(g.y), expf(g.z))
            }
            return tfEncode(lumaR * rgb.x + lumaG * rgb.y + lumaB * rgb.z)
        }
        if ProcessInfo.processInfo.environment["PANO_NOFLOW"] != nil { fields = fields.map { _ in nil } }   // 测试用：关闭局部对齐
        let maxShift = fields.compactMap { f in f.map { zip($0.dx, $0.dy).map { simd_length(SIMD2($0, $1)) }.max() ?? 0 } }.max() ?? 0
        log(String(format: L10n.t("  最大局部位移 %.1f px", "  Max local shift %.1f px"), maxShift))
        for i in 0..<frames.count { frames[i].lowRGB = [] }

        // 内容感知接缝：避开海浪等在两次拍摄间移动的内容
        try checkCancel()
        log(L10n.t("计算接缝", "Computing seams"), 0.52)
        var seams: SeamLabels? = findSeams(maps: maps, boxes: boxes, canvas: canvas, proj: proj, scale: s,
                              grays: frames.map(\.gray), fields: frames.map(\.gainField), shifts: fields, pre: preX,
                              progress: { f in self.log("", 0.52 + 0.07 * f) })
        // 接缝窄带内的精细对齐：消除接缝处细长结构（护栏、电线）的错台，然后按新的位移重算接缝
        try checkCancel()
        log(L10n.t("接缝处精细对齐", "Refining alignment near seams"), 0.59)
        if ProcessInfo.processInfo.environment["PANO_NOREFINE"] == nil && ProcessInfo.processInfo.environment["PANO_NOFLOW"] == nil {
        refineFieldsAtSeams(maps: maps, canvas: canvas, proj: proj, scale: s, grays: frames.map(\.gray),
                            gains: frames.map(\.gainField), fields: &fields, seams: seams!, step: flowStep, pre: preX,
                            progress: { f in self.log("", 0.59 + 0.07 * f) })
        }
        try checkCancel()
        log(L10n.t("重新计算接缝", "Recomputing seams"), 0.66)
        seams = findSeams(maps: maps, boxes: boxes, canvas: canvas, proj: proj, scale: s,
                          grays: frames.map(\.gray), fields: frames.map(\.gainField), shifts: fields, pre: preX,
                          progress: { f in self.log("", 0.66 + 0.07 * f) })
        for i in 0..<frames.count { frames[i].gray = Gray16(w: 0, h: 0, px: []) }

        let outW = canvas.w, outH = canvas.h
        // 最低频带宽度约为短边的 1/4，让残余的大范围亮度差在很宽的范围内过渡
        let levels = max(3, min(10, Int(log2(Double(min(outW, outH)))) - 2))
        let align = 1 << levels
        // 金字塔支持任意尺寸：画布不再补齐，只要求每张图块的起点对齐到 2^levels
        let W = outW, H = outH
        log(L10n.t("输出尺寸 \(outW)×\(outH)，融合频段 \(levels + 1)", "Output size \(outW)×\(outH), \(levels + 1) blend bands"))

        // 7. 全分辨率融合：一遍完成。通道 0–2 为 SDR（编码域），HDR 时通道 3 为 HDR/SDR 亮度比（log2）。
        //    iPhone 增益图为单通道，HDR 与 SDR 之间只差逐像素的亮度倍率，融合这一个比值即可完整还原 HDR。
        let nc = hasHDR ? 4 : 3
        let hdrEps = hdrOffset   // 暗部偏移，避免噪声主导比值；写增益图时用同一偏移
        let framesR = frames
        let renderScale = opt.scale
        /// 读取源图：SDR（Display P3 编码）+ 可选 HDR（扩展线性转为同一编码域）。
        /// 只在串行的预读队列上调用；RGBA 临时区与平面缓冲都复用，避免每张图分配约 1.5 GB 新内存
        final class Buffers { var rgba: [Float] = []; var free: [SharedFloats] = []; let lock = NSLock() }
        let bufs = Buffers()
        let gpu = GPUResampler.shared
        struct Source { var w: Int, h: Int, buf: SharedFloats; var plane: Int { w * h } }
        func loadSource(_ i: Int) throws -> Source {
            let f = framesR[i]
            let sdrImg = try loadCIImage(f.url, hdr: false)
            let (w, h) = renderedSize(sdrImg, scale: renderScale)
            let pl = w * h
            bufs.lock.lock()
            var data = bufs.free.popLast()
            bufs.lock.unlock()
            if data?.count != pl * nc { data = SharedFloats(count: pl * nc, gpu: gpu) }
            let buf = data!
            do {
                let D = buf.ptr
                renderInto(sdrImg, colorSpace: displayP3, scale: renderScale, rgba: &bufs.rgba, planes: D)
                if hasHDR {
                    let hdrImg = try loadCIImage(f.url, hdr: true)
                    let Rt = D + 3 * pl
                    let rField = f.ratioField
                    if renderedSize(hdrImg, scale: renderScale) == (w, h) {
                        renderTiles(hdrImg, colorSpace: linearP3, scale: renderScale, rgba: &bufs.rgba) { y0, th, R, w in
                            if let g = GPUExtra.shared, let sb = buf.mtl,
                               g.hdrRatioTile(sdrBuf: sb, hdrRgba: R, rField: rField, w: w, h: h, y0: y0, th: th, hdrEps: hdrEps) { return }
                            parallelFor(th) { ty in
                                let row = R + ty * w * 4, o = (y0 + ty) * w
                                for x in 0..<w {
                                    let i = o + x
                                    let yh = lumaR * max(row[4 * x], 0) + lumaG * max(row[4 * x + 1], 0) + lumaB * max(row[4 * x + 2], 0)
                                    let ys = lumaR * tfDecode(D[i]) + lumaG * tfDecode(D[pl + i]) + lumaB * tfDecode(D[2 * pl + i])
                                    var r = log2f((yh + hdrEps) / (max(ys, 0) + hdrEps))
                                    if !rField.isEmpty {
                                        r += logGainAt(rField, u: Float(x) / Float(max(w - 1, 1)), v: Float(y0 + ty) / Float(max(h - 1, 1))).x / logf(2)
                                    }
                                    Rt[i] = max(0, r)
                                }
                            }
                        }
                    } else {
                        Rt.initialize(repeating: 0, count: pl)   // 尺寸不一致（不应发生）时按 SDR 处理
                    }
                }
            }
            return Source(w: w, h: h, buf: buf)
        }
        // 后台预读下一张，与当前图的融合并行
        final class Slot { var value: Result<Source, Error>? }
        let slot = Slot(), group = DispatchGroup(), prefetchQ = DispatchQueue(label: "prefetch", qos: opt.ecoMode ? .background : .userInitiated, autoreleaseFrequency: .workItem)
        func prefetch(_ i: Int) {
            group.enter()
            prefetchQ.async {
                slot.value = autoreleasepool { Result { try loadSource(i) } }
                sharedCIContext.clearCaches()
                group.leave()
            }
        }

        // 每张图在画布上的区域：外扩并对齐到 2^levels
        let regions: [IRect] = boxes.map { bx in
            let r = IRect(x0: bx.x0 - canvas.x0 - 32, y0: bx.y0 - canvas.y0 - 32, x1: bx.x1 - canvas.x0 + 32, y1: bx.y1 - canvas.y0 + 32)
            return IRect(x0: max(0, r.x0 / align * align), y0: max(0, r.y0 / align * align),
                         x1: min(W, r.x1), y1: min(H, r.y1))
        }
        // 图块缓冲在各张图之间复用，避免反复分配与缺页
        let maxPl = regions.map { $0.isEmpty ? 0 : $0.w * $0.h }.max() ?? 0
        var patchBuf: SharedFloats? = SharedFloats(count: maxPl * nc, gpu: gpu)
        var validBuf: SharedFloats? = SharedFloats(count: maxPl, gpu: gpu)
        var seamBuf: SharedFloats? = SharedFloats(count: maxPl, gpu: gpu)
        var gpuUsed = false

        let blender = MultiBandBlender(w: W, h: H, levels: levels, channels: nc)
        // 接缝羽化半径：金字塔最细的几层里接缝掩膜几乎是硬切，水波这类细密、两次拍摄间还在变化的纹理会在接缝处断开；
        // 先把掩膜模糊一圈，让细节也在约 2×半径的宽度内渐变
        let featherR = ProcessInfo.processInfo.environment["PANO_NOFEATHER"] != nil ? 0 : max(3, Int((10 * opt.scale).rounded()))
        // 静态 GPU 缓冲只在循环外上传一次，避免每帧重复拷贝接缝表与画布增益表
        var labelsBuf: MTLBuffer? = nil
        var preLutBuf: MTLBuffer? = nil
        var canvasGainsBuf: MTLBuffer? = nil
        if let gpu {
            labelsBuf = seams!.labels.withUnsafeBytes { gpu.buffer(bytes: $0.baseAddress!, length: $0.count) }
            if let preX {
                preLutBuf = preX.lutFloat.withUnsafeBytes { gpu.buffer(bytes: $0.baseAddress!, length: $0.count) }
            } else {
                preLutBuf = gpu.dummyFloatBuf
            }
            if !gC.isEmpty {
                let cg = gC + gA + gX
                canvasGainsBuf = cg.withUnsafeBytes { gpu.buffer(bytes: $0.baseAddress!, length: $0.count) }
            } else {
                canvasGainsBuf = gpu.dummyFloatBuf
            }
        }
        prefetch(0)
        for i in 0..<frames.count {
            log(L10n.t("融合 \(i + 1)/\(frames.count)", "Blending \(i + 1)/\(frames.count)"), 0.73 + 0.16 * Double(i) / Double(frames.count))
            group.wait()
            try checkCancel()
            let src = try slot.value!.get()
            slot.value = nil
            defer {
                // 归还平面缓冲供后续预读复用
                bufs.lock.lock(); bufs.free.append(src.buf); bufs.lock.unlock()
            }
            if i + 1 < frames.count { prefetch(i + 1) }

            let r = regions[i]
            if r.isEmpty { continue }
            autoreleasepool {
            let f = frames[i]
            let shift = fields[i]
            let sm = WarpMap(cam: f.cam, proj: proj, scale: s,
                             srcScaleX: Double(src.w) / Double(f.w), srcScaleY: Double(src.h) / Double(f.h), w: src.w, h: src.h)
            // 接缝判定使用全分辨率几何；输出比例为 100% 时与采样几何相同，直接复用
            let gi = maps[i]
            let sameGeom = src.w == f.w && src.h == f.h
            let others = overlaps[i].map { maps[$0] }
            let otherIdx = overlaps[i]
            var otherPos = [Int](repeating: -1, count: frames.count)   // 图像编号 -> others 中的下标
            for (k, j) in otherIdx.enumerated() { otherPos[j] = k }
            let SL = seams!.labels, sw2 = seams!.w
            let rw = r.w, rh = r.h, pl = rw * rh
            let field = f.gainField
            let sw = src.w, sh = src.h, spl = src.plane
            let S = src.buf.ptr, P = patchBuf!.ptr, V = validBuf!.ptr, MS = seamBuf!.ptr
            // GPU：逐像素算法与下面的 CPU 实现相同
            var done = false
            if let gpu, let labelsBuf, let preLutBuf, let canvasGainsBuf,
               let sb = src.buf.mtl, let pb = patchBuf!.mtl, let vb = validBuf!.mtl, let mb = seamBuf!.mtl {
                var params = GPUResampleParams(
                    ox: Int32(canvas.x0 + r.x0), oy: Int32(canvas.y0 + r.y0), rw: Int32(rw), rh: Int32(rh),
                    invScale: Float(1 / s), proj: proj == .cylindrical ? 1 : proj == .spherical ? 2 : 0,
                    nc: Int32(nc), spl: Int32(spl), sameGeom: sameGeom ? 1 : 0, self_: Int32(i),
                    nOthers: Int32(others.count), hasGain: field.isEmpty ? 0 : (opt.exposureRecovery ? (gC.isEmpty ? 2 : 3) : 1),
                    labelW: Int32(sw2), labelX0: Int32(r.x0), labelY0: Int32(r.y0),
                    hasShift: shift == nil ? 0 : 1,
                    shCanvasX0: Int32(shift?.canvasX0 ?? 0), shCanvasY0: Int32(shift?.canvasY0 ?? 0),
                    shX0: Int32(shift?.x0 ?? 0), shY0: Int32(shift?.y0 ?? 0), shW: Int32(shift?.w ?? 0), shH: Int32(shift?.h ?? 0),
                    shStep: Int32(shift?.step ?? 1), gainGX: Int32(gainGridX), gainGY: Int32(gainGridY))
                if let preX {
                    params.hasPre = 1
                    params.preLutN = Int32(PreXform.lutN)
                    params.preCx = Float(preX.c.x); params.preCy = Float(preX.c.y)
                    params.preCa = Float(preX.ca); params.preSa = Float(preX.sa)
                    params.preXo = Float(preX.xo); params.preW1 = Float(preX.w1); params.preH1 = Float(preX.h1)
                }
                if !gC.isEmpty {
                    params.canvasLW = Int32(lW); params.canvasLH = Int32(lH)
                    params.canvasLS = Float(ls); params.canvasLX0 = Float(bounds.x0); params.canvasLY0 = Float(bounds.y0)
                    params.peakK = 1 / opt.lightStrength - 1
                }
                let gainSmall = field.isEmpty ? [] : (gC.isEmpty ? field : field + f.protectGrid)
                done = gpu.run(params: params, sample: GPUWarp(sm, index: i), geom: GPUWarp(gi, index: i),
                               others: zip(others, otherIdx).map { GPUWarp($0.0, index: $0.1) },
                               src: sb, patch: pb, valid: vb, seam: mb, labelsBuf: labelsBuf,
                               shift: shift, gain: gainSmall, preLutBuf: preLutBuf, canvasGainsBuf: canvasGainsBuf)
                if done { gpuUsed = true }
            }
            if !done {
                let us = (0..<rw).map { Double(canvas.x0 + r.x0 + $0) / s }
                let sus = us.map { sin($0) }, cus = us.map { cos($0) }
                parallelFor(rh) { y in
                    let Yc = Double(canvas.y0 + r.y0 + y)
                    let v = Yc / s, sv = sin(v), cv = cos(v)
                    let row = y * rw
                    // 行缓冲：3 个通道的对数增益 + 临时区
                    let buf = UnsafeMutablePointer<Float>.allocate(capacity: rw * 15)   // 3 个通道的增益 + 6 个通道的临时区 + 保留 P + 最强压暗 + 发光面 E + 平均压暗
                    defer { buf.deallocate() }
                    buf.initialize(repeating: 0, count: rw * 15)
                    let prot = f.protectGrid
                    for x in 0..<rw {
                        let o = row + x
                        var d: Vec3
                        if preX == nil {
                            d = proj.inverse(u: us[x], su: sus[x], cu: cus[x], v: v, sv: sv, cv: cv)
                            if let sf = shift {
                                let (ddx, ddy) = sf.at(Double(canvas.x0 + r.x0 + x), Yc)
                                if ddx != 0 || ddy != 0 {
                                    d = proj.inverse((Double(canvas.x0 + r.x0 + x) + Double(ddx)) / s, (Yc + Double(ddy)) / s)
                                }
                            }
                        } else {
                            var sx = Double(canvas.x0 + r.x0 + x), sy = Yc
                            if let sf = shift {
                                let (ddx, ddy) = sf.at(sx, sy)
                                sx += Double(ddx); sy += Double(ddy)
                            }
                            let q = preX!.inverse(sx, sy)
                            d = proj.inverse(q.x / s, q.y / s)
                        }
                        guard let p = sm.project(d) else { V[o] = 0; MS[o] = 0; continue }
                        // 双三次采样（可分离），所有通道共用权重与偏移
                        let fx = Float(p.x), fy = Float(p.y)
                        let ix = Int(floor(fx)), iy = Int(floor(fy))
                        let (wx0, wx1, wx2, wx3) = cubicWeights(fx - Float(ix))
                        let (wy0, wy1, wy2, wy3) = cubicWeights(fy - Float(iy))
                        let c0 = min(max(ix - 1, 0), sw - 1), c1 = min(max(ix, 0), sw - 1)
                        let c2 = min(max(ix + 1, 0), sw - 1), c3 = min(max(ix + 2, 0), sw - 1)
                        let r0 = min(max(iy - 1, 0), sh - 1) * sw, r1 = min(max(iy, 0), sh - 1) * sw
                        let r2 = min(max(iy + 1, 0), sh - 1) * sw, r3 = min(max(iy + 2, 0), sh - 1) * sw
                        for c in 0..<nc {
                            let b = S + c * spl
                            @inline(__always) func h(_ ro: Int) -> Float { wx0 * b[ro + c0] + wx1 * b[ro + c1] + wx2 * b[ro + c2] + wx3 * b[ro + c3] }
                            P[c * pl + o] = wy0 * h(r0) + wy1 * h(r1) + wy2 * h(r2) + wy3 * h(r3)
                        }
                        V[o] = 1
                        if !field.isEmpty {
                            let g = logGainAt(field, u: Float(p.x / Double(sw - 1)), v: Float(p.y / Double(sh - 1)))
                            buf[x] = g.x; buf[rw + x] = g.y; buf[2 * rw + x] = g.z
                            if !gC.isEmpty {
                                let lx = Float((Double(canvas.x0 + r.x0 + x) - Double(bounds.x0) + 0.5) * ls - 0.5)
                                let ly = Float((Yc - Double(bounds.y0) + 0.5) * ls - 0.5)
                                let gm = gC.withUnsafeBufferPointer { sampleBilinear($0.baseAddress!, lW, lH, lx, ly) }
                                let pu = Float(p.x / Double(sw - 1)), pvv = Float(p.y / Double(sh - 1))
                                let ga = gA.withUnsafeBufferPointer { sampleBilinear($0.baseAddress!, lW, lH, lx, ly) }
                                buf[9 * rw + x] = protectAt(prot, u: pu, v: pvv, plane: 0)    // 发光面量
                                buf[10 * rw + x] = gm
                                buf[11 * rw + x] = protectAt(prot, u: pu, v: pvv, plane: 1)   // 非发光面量
                                buf[12 * rw + x] = ga
                                buf[13 * rw + x] = gX.withUnsafeBufferPointer { sampleBilinear($0.baseAddress!, lW, lH, lx, ly) }
                                buf[14 * rw + x] = protectAt(prot, u: pu, v: pvv, plane: 2)   // 峰值资格
                            }
                        }
                        // 接缝：优先按内容感知的归属图；归属图像在此像素无效时，退回“离各自边缘最远”
                        guard let pg = sameGeom ? p : gi.project(d) else { MS[o] = 0; continue }
                        let lab = Int(SL[((r.y0 + y) >> 1) * sw2 + ((r.x0 + x) >> 1)])
                        if lab == i { MS[o] = 1; continue }
                        if lab != Int(SeamLabels.empty), lab < otherPos.count, otherPos[lab] >= 0, others[otherPos[lab]].project(d) != nil { MS[o] = 0; continue }
                        let wi = gi.weight(pg)
                        var mine = true
                        for (k, om) in others.enumerated() {
                            guard let q = om.project(d) else { continue }
                            let wj = om.weight(q)
                            if wj > wi || (wj == wi && otherIdx[k] < i) { mine = false; break }
                        }
                        MS[o] = mine ? 1 : 0
                    }
                    if !field.isEmpty {
                        // 增益在线性域施加，再过共用的软肩部曲线：整行向量化
                        var n = Int32(3 * rw)
                        vvexpf(buf, buf, &n)
                        applyGainShoulderRow(P + row, plane: pl, buf, rw, ratio: nc == 4 ? P + 3 * pl + row : nil, tmp: buf + 3 * rw, shoulder: opt.exposureRecovery,
                                             protect: gC.isEmpty ? nil : UnsafePointer(buf + 9 * rw), peak: 1 / opt.lightStrength - 1)
                    }
                }
            }
            if !(patchBuf?.mtl != nil && validBuf?.mtl != nil &&
                 GPUExtra.shared?.fillHoles(data: patchBuf!.mtl!, channels: nc, valid: validBuf!.mtl!, w: rw, h: rh) == true) {
                fillHolesInPlace(P, channels: nc, valid: V, w: rw, h: rh)
            }
            if featherR > 0 {
                if !(seamBuf?.mtl != nil && validBuf?.mtl != nil &&
                     GPUExtra.shared?.featherSeamMask(mask: seamBuf!.mtl!, valid: validBuf!.mtl!, w: rw, h: rh, radius: featherR) == true) {
                    featherSeamMask(MS, valid: V, w: rw, h: rh, radius: featherR)
                }
            }
            blender.feed(data: patchBuf!, mask: seamBuf!, rect: r)
            }
        }
        if gpuUsed { log(L10n.t("  重采样：GPU（Metal）", "  Resampling: GPU (Metal)")) }
        patchBuf = nil; validBuf = nil; seamBuf = nil
        bufs.free = []; bufs.rgba = []   // 释放预读缓冲
        labelsBuf = nil; preLutBuf = nil; canvasGainsBuf = nil
        seams = nil; fields = []; gC = []; gA = []; gX = []
        try checkCancel()
        log(L10n.t("金字塔重建", "Reconstructing pyramid"), 0.89)
        let blendedPair = blender.result()
        var blendedImg: SharedFloats? = blendedPair.0
        var blendedCover: SharedFloats? = blendedPair.1

        let opl = outW * outH, cpl = W * H
        if opt.deband {
            // 原片（8 位 JPEG/HEIC）的量化台阶在大面积天空中形成色带；在浮点结果上抹平（见 Deband.swift）
            log(L10n.t("消除色彩断层", "Debanding flat areas"), 0.92)
            debandPlanes(blendedImg!.ptr, planeStride: cpl, w: W, h: H, coverage: UnsafePointer(blendedCover!.ptr), scale: opt.scale)
        }

        // 先生成掩码并立刻释放覆盖率缓冲，再逐通道打包 SDR（16 位）与单通道 HDR 亮度比（半精度 log2），每打包完一个平面即 madvise(MADV_FREE)
        try checkCancel()
        log(L10n.t("整理结果", "Preparing result"), 0.94)
        var mask = [UInt8](unsafeUninitializedCapacity: opl) { _, count in count = opl }
        do {
            let C = UnsafePointer(blendedCover!.ptr)
            mask.withUnsafeMutableBufferPointer { mp in
                let M = mp.baseAddress!
                parallelFor(outH) { y in
                    for x in 0..<outW { M[y * outW + x] = C[y * W + x] > 0 ? 255 : 0 }
                }
            }
        }
        blendedCover = nil

        var sdr: [[UInt16]] = []
        var hdrRatio: [UInt16]? = nil
        if let g = GPUExtra.shared, let bm = blendedImg!.mtl,
           let packed = g.packResult(blended: bm, outW: outW, outH: outH, W: W, hasHDR: hasHDR) {
            sdr = packed.sdr; hdrRatio = packed.hdrRatio
        } else {
            let R = UnsafePointer(blendedImg!.ptr)
            sdr.reserveCapacity(3)
            for c in 0..<3 {
                var plane = [UInt16](unsafeUninitializedCapacity: opl) { _, count in count = opl }
                plane.withUnsafeMutableBufferPointer { sp in
                    let D = sp.baseAddress!
                    parallelFor(outH) { y in
                        for x in 0..<outW { D[y * outW + x] = UInt16(min(max(R[c * cpl + y * W + x], 0), 1) * 65535 + 0.5) }
                    }
                }
                sdr.append(plane)
                madviseFree(UnsafeRawPointer(R + c * cpl), bytes: cpl * 4)
            }
            if hasHDR {
                var ratio = [UInt16](unsafeUninitializedCapacity: opl) { _, count in count = opl }
                ratio.withUnsafeMutableBufferPointer { hp in
                    let H16 = hp.baseAddress!
                    parallelFor(outH) { y in
                        var rowF = [Float](repeating: 0, count: outW)
                        for x in 0..<outW { rowF[x] = min(max(R[3 * cpl + y * W + x], 0), 65504) }
                        rowF.withUnsafeMutableBufferPointer { rp in
                            var srcV = vImage_Buffer(data: rp.baseAddress!, height: 1, width: vImagePixelCount(outW), rowBytes: outW * 4)
                            var dstV = vImage_Buffer(data: H16 + y * outW, height: 1, width: vImagePixelCount(outW), rowBytes: outW * 2)
                            vImageConvert_PlanarFtoPlanar16F(&srcV, &dstV, 0)
                        }
                    }
                }
                hdrRatio = ratio
                madviseFree(UnsafeRawPointer(R + 3 * cpl), bytes: cpl * 4)
            }
        }
        blendedImg = nil   // 释放

        // 元数据取最靠近全景中心的那张
        var refIdx = 0, bestDist = Double.infinity
        let cxp = Double(canvas.x0 + canvas.x1) / 2, cyp = Double(canvas.y0 + canvas.y1) / 2
        for (i, b) in boxes.enumerated() {
            let d = hypot(Double(b.x0 + b.x1) / 2 - cxp, Double(b.y0 + b.y1) / 2 - cyp)
            if d < bestDist { bestDist = d; refIdx = i }
        }
        try checkCancel()
        log(L10n.t("生成预览", "Generating preview"), 0.95)
        let result = StitchResult(width: outW, height: outH, sdr: sdr, hdrRatio: hdrRatio, mask: mask,
                                  properties: frames[refIdx].meta.properties,
                                  sourceURL: frames[0].url)
        result.skipped = skippedNames
        result.projectionName = proj.displayName
        log(String(format: L10n.t("完成（%.1f 秒）", "Done (%.1f s)"), Date().timeIntervalSince(t0) - waitClock.seconds), 1)   // 不含等待用户操作的时间
        return result
    }
}

/// 接缝掩膜羽化：盒式模糊两遍（三角核，宽约 2×radius），再乘以有效区，避免把权重泄漏到该图没有像素的地方
func featherSeamMask(_ M: UnsafeMutablePointer<Float>, valid V: UnsafePointer<Float>, w: Int, h: Int, radius r: Int) {
    let n = w * h
    guard n > 0, r > 0 else { return }
    // 整块全 0 或全 1（没有接缝）时跳过
    var lo = Float.infinity, hi = -Float.infinity
    for i in stride(from: 0, to: n, by: 5) { lo = min(lo, M[i]); hi = max(hi, M[i]) }
    if !(lo < hi) { return }
    let t = UnsafeMutablePointer<Float>.allocate(capacity: n), o = UnsafeMutablePointer<Float>.allocate(capacity: n)
    defer { t.deallocate(); o.deallocate() }
    // 按窗口内实际像素数归一化（边界截断）
    func normalize(_ P: UnsafeMutablePointer<Float>) {
        parallelFor(h) { y in
            let cy = min(y + r, h - 1) - max(y - r, 0) + 1
            for x in 0..<w { P[y * w + x] /= Float((min(x + r, w - 1) - max(x - r, 0) + 1) * cy) }
        }
    }
    boxSumPlanes(UnsafePointer(M), tmp: t, into: o, w, h, r, planes: 1); normalize(o)
    boxSumPlanes(UnsafePointer(o), tmp: t, into: M, w, h, r, planes: 1); normalize(M)
    parallelFor(h) { y in for x in 0..<w where V[y * w + x] <= 0 { M[y * w + x] = 0 } }
}
