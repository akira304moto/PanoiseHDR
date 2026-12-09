import Foundation

// MARK: - 画布旋转几何

/// 旋转校正的坐标系：画布绕中心旋转 angle 度（正值 = 顺时针），输出画面取旋转后内容的外接框，
/// 所以任何内容都不会被转出画面，转出的空角为透明。
/// 裁剪框（IRect）、预览与导出使用的都是这个输出坐标系；angle = 0 时与原画布完全一致。
struct CanvasRotation {
    let srcW: Int, srcH: Int
    let angle: Double
    let frameW: Int, frameH: Int
    let mask: [UInt8]
    /// 手动地平线校正：每个源画布列的竖直位移（画布像素，正 = 内容下移）。先位移、再旋转；nil = 不校正
    let shift: [Float]?
    private let cosA: Double, sinA: Double
    private let cx0: Double, cy0: Double, cx1: Double, cy1: Double

    /// 旋转后的外接框尺寸
    static func frameSize(width: Int, height: Int, angle: Double) -> (w: Int, h: Int) {
        if angle == 0 { return (width, height) }
        let t = abs(angle) * Double.pi / 180
        let c = cos(t), s = sin(t)
        return (Int(ceil(Double(width) * c + Double(height) * s - 1e-9)),
                Int(ceil(Double(width) * s + Double(height) * c - 1e-9)))
    }

    init(srcW: Int, srcH: Int, angle: Double, mask: [UInt8], shift: [Float]? = nil) {
        self.srcW = srcW; self.srcH = srcH; self.angle = angle; self.mask = mask; self.shift = shift
        let f = CanvasRotation.frameSize(width: srcW, height: srcH, angle: angle)
        frameW = f.w; frameH = f.h
        let t = angle * Double.pi / 180
        cosA = cos(t); sinA = sin(t)
        cx0 = Double(srcW) / 2; cy0 = Double(srcH) / 2
        cx1 = Double(f.w) / 2; cy1 = Double(f.h) / 2
    }

    /// 输出像素 (x, y) 的中心在源画布上的位置（以像素中心为整数的格点坐标）
    @inline(__always) private func source(_ x: Int, _ y: Int) -> (Double, Double) {
        let dx = Double(x) + 0.5 - cx1, dy = Double(y) + 0.5 - cy1
        let sx = cosA * dx + sinA * dy + cx0 - 0.5
        var sy = -sinA * dx + cosA * dy + cy0 - 0.5
        if let s = shift { sy -= shiftAt(s, sx) }
        return (sx, sy)
    }

    /// 列间线性插值（列中心为整数坐标），超出范围取端点
    @inline(__always) private func shiftAt(_ s: [Float], _ sx: Double) -> Double {
        let n = s.count
        if n == 0 { return 0 }
        let t = min(max(sx, 0), Double(n - 1))
        let i = min(Int(t), n - 2 >= 0 ? n - 2 : 0)
        if n == 1 { return Double(s[0]) }
        let f = t - Double(i)
        return Double(s[i]) * (1 - f) + Double(s[i + 1]) * f
    }

    /// 该输出像素是否完全落在有图像的区域内（双线性取样的四个邻点都有图像）
    @inline(__always) func valid(_ x: Int, _ y: Int) -> Bool {
        if angle == 0 && shift == nil {
            return x >= 0 && y >= 0 && x < srcW && y < srcH && mask[y * srcW + x] != 0
        }
        let (sx, sy) = source(x, y)
        let ix = Int(floor(sx)), iy = Int(floor(sy))
        guard ix >= 0, iy >= 0, ix + 1 < srcW, iy + 1 < srcH else { return false }
        let i = iy * srcW + ix
        return mask[i] != 0 && mask[i + 1] != 0 && mask[i + srcW] != 0 && mask[i + srcW + 1] != 0
    }

    /// 行 y 上 [x0, x1) 是否都有图像
    func rowValid(_ y: Int, _ x0: Int, _ x1: Int) -> Bool {
        var x = x0
        while x < x1 { if !valid(x, y) { return false }; x += 1 }
        return true
    }

    /// 列 x 上 [y0, y1) 是否都有图像
    func colValid(_ x: Int, _ y0: Int, _ y1: Int) -> Bool {
        var y = y0
        while y < y1 { if !valid(x, y) { return false }; y += 1 }
        return true
    }

    /// 导出取样：双线性，权重只计有图像的邻点并归一化（边缘不会变暗）；覆盖不足一半时为透明（nil）
    func tap(_ x: Int, _ y: Int) -> BilinearTap? {
        let (sx, sy) = source(x, y)
        let fl = floor(sx), fm = floor(sy)
        let ix = Int(fl), iy = Int(fm)
        let fx = Float(sx - fl), fy = Float(sy - fm)
        func inside(_ px: Int, _ py: Int) -> Bool { px >= 0 && py >= 0 && px < srcW && py < srcH }
        func weight(_ px: Int, _ py: Int, _ w: Float) -> Float { inside(px, py) && mask[py * srcW + px] != 0 ? w : 0 }
        func index(_ px: Int, _ py: Int) -> Int { inside(px, py) ? py * srcW + px : 0 }
        let w0 = weight(ix, iy, (1 - fx) * (1 - fy))
        let w1 = weight(ix + 1, iy, fx * (1 - fy))
        let w2 = weight(ix, iy + 1, (1 - fx) * fy)
        let w3 = weight(ix + 1, iy + 1, fx * fy)
        let total = w0 + w1 + w2 + w3
        guard total >= 0.5 else { return nil }
        let inv = 1 / total
        return BilinearTap(i0: index(ix, iy), i1: index(ix + 1, iy), i2: index(ix, iy + 1), i3: index(ix + 1, iy + 1),
                           w0: w0 * inv, w1: w1 * inv, w2: w2 * inv, w3: w3 * inv)
    }
}

/// 一个输出像素对应的四个源像素下标与（已归一化的）权重
struct BilinearTap {
    var i0 = 0, i1 = 0, i2 = 0, i3 = 0
    var w0: Float = 0, w1: Float = 0, w2: Float = 0, w3: Float = 0

    @inline(__always) func blend(_ plane: [UInt16]) -> Float {
        Float(plane[i0]) * w0 + Float(plane[i1]) * w1 + Float(plane[i2]) * w2 + Float(plane[i3]) * w3
    }
    @inline(__always) func blendHalf(_ plane: [UInt16]) -> Float {
        halfToFloat(plane[i0]) * w0 + halfToFloat(plane[i1]) * w1 + halfToFloat(plane[i2]) * w2 + halfToFloat(plane[i3]) * w3
    }
}

// MARK: - 不透明网格

/// 固定的边（像素）。left / top 是该边的位置，right / bottom 是该边的位置（不含）。
struct CropPins {
    var left: Int?, right: Int?, top: Int?, bottom: Int?
    var isEmpty: Bool { left == nil && right == nil && top == nil && bottom == nil }
}

/// 网格坐标下的固定边：left / top 为起始格，right / bottom 为结束格（不含）
struct CellPins {
    var left: Int?, right: Int?, top: Int?, bottom: Int?
}

/// 把输出画面划成 q×q 的格子，true 表示整格都有图像（保守判断）。
/// 带四个方向的连续可用格数（按需计算），用于在固定若干条边时 O(n) 求最优矩形。
final class OpaqueGrid {
    let w: Int, h: Int, q: Int
    let ok: [Bool]
    /// 从该格起向右 / 以该格结尾向左 / 从该格起向下 / 以该格结尾向上，连续可用的格数
    lazy var right: [Int32] = OpaqueGrid.horizontalRuns(self.ok, self.w, self.h, reverse: false)
    lazy var left: [Int32] = OpaqueGrid.horizontalRuns(self.ok, self.w, self.h, reverse: true)
    lazy var down: [Int32] = OpaqueGrid.verticalRuns(self.ok, self.w, self.h, reverse: false)
    lazy var up: [Int32] = OpaqueGrid.verticalRuns(self.ok, self.w, self.h, reverse: true)

    init(w: Int, h: Int, q: Int, ok: [Bool]) {
        self.w = w; self.h = h; self.q = q; self.ok = ok
    }

    /// 未旋转：整格都被图像覆盖才算可用（与默认「不透明边界」裁剪的判据一致）
    static func identity(mask: [UInt8], w: Int, h: Int, maxCells: Int) -> OpaqueGrid {
        let q = max(1, Int(ceil(Double(max(w, h)) / Double(maxCells))))
        let gw = max(1, w / q), gh = max(1, h / q)
        var ok = [Bool](repeating: false, count: gw * gh)
        ok.withUnsafeMutableBufferPointer { buf in
            let B = buf.baseAddress!
            mask.withUnsafeBufferPointer { mp in
                let M = mp.baseAddress!
                parallelFor(gh) { cy in
                    for cx in 0..<gw {
                        var full = true
                        outer: for dy in 0..<q {
                            let row = (cy * q + dy) * w + cx * q
                            for dx in 0..<q where M[row + dx] == 0 { full = false; break outer }
                        }
                        B[cy * gw + cx] = full
                    }
                }
            }
        }
        return OpaqueGrid(w: gw, h: gh, q: q, ok: ok)
    }

    /// 旋转后：取格子四角、四边中点与中心共九个点精确判断；漏网的细小缺口由 CropSolver 的像素级修边兜底
    static func rotated(_ rot: CanvasRotation, maxCells: Int) -> OpaqueGrid {
        let q = max(1, Int(ceil(Double(max(rot.frameW, rot.frameH)) / Double(maxCells))))
        let gw = max(1, rot.frameW / q), gh = max(1, rot.frameH / q)
        var ok = [Bool](repeating: false, count: gw * gh)
        ok.withUnsafeMutableBufferPointer { buf in
            let B = buf.baseAddress!
            parallelFor(gh) { cy in
                let y0 = cy * q, y1 = y0 + q - 1, ym = y0 + (q - 1) / 2
                for cx in 0..<gw {
                    let x0 = cx * q, x1 = x0 + q - 1, xm = x0 + (q - 1) / 2
                    B[cy * gw + cx] = rot.valid(x0, y0) && rot.valid(x1, y0) && rot.valid(x0, y1) && rot.valid(x1, y1)
                        && rot.valid(xm, y0) && rot.valid(xm, y1) && rot.valid(x0, ym) && rot.valid(x1, ym) && rot.valid(xm, ym)
                }
            }
        }
        return OpaqueGrid(w: gw, h: gh, q: q, ok: ok)
    }

    private static func horizontalRuns(_ ok: [Bool], _ w: Int, _ h: Int, reverse: Bool) -> [Int32] {
        var out = [Int32](repeating: 0, count: w * h)
        for y in 0..<h {
            var run: Int32 = 0
            if reverse {
                for x in 0..<w { run = ok[y * w + x] ? run + 1 : 0; out[y * w + x] = run }
            } else {
                for x in stride(from: w - 1, through: 0, by: -1) { run = ok[y * w + x] ? run + 1 : 0; out[y * w + x] = run }
            }
        }
        return out
    }

    private static func verticalRuns(_ ok: [Bool], _ w: Int, _ h: Int, reverse: Bool) -> [Int32] {
        var out = [Int32](repeating: 0, count: w * h)
        for x in 0..<w {
            var run: Int32 = 0
            if reverse {
                for y in 0..<h { run = ok[y * w + x] ? run + 1 : 0; out[y * w + x] = run }
            } else {
                for y in stride(from: h - 1, through: 0, by: -1) { run = ok[y * w + x] ? run + 1 : 0; out[y * w + x] = run }
            }
        }
        return out
    }

    // MARK: 最优矩形

    /// 直方图栈法：枚举所有极大矩形，取 宽³·高 最大者（与默认裁剪同一评分：全景更看重宽度）。
    /// bars[i] 是第 i 个单元的可用长度；lenIsWidth 表示「长度」方向是宽（否则是高）。
    /// 返回连续单元区间 [lo, hi) 与长度 len；长度须 ≥ minLen、区间 ≥ minSpan。
    static func histogramBest(_ bars: [Int32], lenIsWidth: Bool, minLen: Int, minSpan: Int)
        -> (lo: Int, hi: Int, len: Int, score: Double)? {
        var stack: [Int] = []
        var best: (lo: Int, hi: Int, len: Int, score: Double)?
        let n = bars.count
        for i in 0...n {
            let cur: Int32 = i < n ? bars[i] : 0
            while let top = stack.last, bars[top] >= cur {
                stack.removeLast()
                let len = Int(bars[top])
                if len == 0 { continue }
                let lo = stack.last.map { $0 + 1 } ?? 0
                let span = i - lo
                if len >= minLen && span >= minSpan {
                    let score = lenIsWidth ? pow(Double(len), 3) * Double(span) : pow(Double(span), 3) * Double(len)
                    if best == nil || score > best!.score { best = (lo, i, len, score) }
                }
            }
            stack.append(i)
        }
        return best
    }

    /// 固定在一个角：沿一列的连续长度逐行取最小值，枚举另一端
    private func scanRows(_ runs: [Int32], col: Int, from: Int, step: Int, minW: Int, minH: Int) -> (len: Int, n: Int)? {
        var run = Int.max, n = 0, y = from
        var best: (len: Int, n: Int)?
        var bestScore = 0.0
        while y >= 0 && y < h {
            run = min(run, Int(runs[y * w + col]))
            if run == 0 { break }
            n += 1
            if run >= minW && n >= minH {
                let s = pow(Double(run), 3) * Double(n)
                if s > bestScore { bestScore = s; best = (run, n) }
            }
            y += step
        }
        return best
    }

    private func bestFree(_ minW: Int, _ minH: Int) -> IRect? {
        let u = up
        var bars = [Int32](repeating: 0, count: w)
        var best: IRect?
        var bestScore = 0.0
        for y in 0..<h {
            for x in 0..<w { bars[x] = u[y * w + x] }
            if let b = OpaqueGrid.histogramBest(bars, lenIsWidth: false, minLen: minH, minSpan: minW), b.score > bestScore {
                bestScore = b.score
                best = IRect(x0: b.lo, y0: y + 1 - b.len, x1: b.hi, y1: y + 1)
            }
        }
        return best
    }

    /// 连续可用的区间：start / end 都给出则必须整段可用；只给一端则从该端向另一侧延伸；都不给取最长的一段
    static func span(_ ok: [Bool], start: Int?, end: Int?, minLen: Int) -> (Int, Int)? {
        let n = ok.count
        if let a = start, let b = end {
            guard b - a >= minLen, a >= 0, b <= n else { return nil }
            for i in a..<b where !ok[i] { return nil }
            return (a, b)
        }
        if let a = start {
            guard a >= 0, a < n else { return nil }
            var e = a
            while e < n && ok[e] { e += 1 }
            return e - a >= minLen ? (a, e) : nil
        }
        if let b = end {
            guard b >= 1, b <= n else { return nil }
            var s = b
            while s > 0 && ok[s - 1] { s -= 1 }
            return b - s >= minLen ? (s, b) : nil
        }
        var best: (Int, Int)?
        var i = 0
        while i < n {
            if ok[i] {
                var j = i
                while j < n && ok[j] { j += 1 }
                if j - i >= minLen, best == nil || j - i > best!.1 - best!.0 { best = (i, j) }
                i = j
            } else { i += 1 }
        }
        return best
    }

    /// 固定给定的边（可同时固定多条，含相对的两条），其余边在不透明范围内取最优；无解返回 nil。结果为网格坐标。
    func best(_ p: CellPins, minW: Int, minH: Int) -> IRect? {
        if let l = p.left, l < 0 || l >= w { return nil }
        if let r = p.right, r < 1 || r > w { return nil }
        if let t = p.top, t < 0 || t >= h { return nil }
        if let b = p.bottom, b < 1 || b > h { return nil }

        // 左右都固定：宽度已定，逐行看这一段宽度是否可用，再沿竖直方向取区间
        if let l = p.left, let r = p.right {
            let wd = r - l
            guard wd >= minW else { return nil }
            let runs = right
            var okRow = [Bool](repeating: false, count: h)
            for y in 0..<h { okRow[y] = Int(runs[y * w + l]) >= wd }
            guard let sp = OpaqueGrid.span(okRow, start: p.top, end: p.bottom, minLen: minH) else { return nil }
            return IRect(x0: l, y0: sp.0, x1: r, y1: sp.1)
        }
        // 上下都固定：高度已定，逐列看这一段高度是否可用，再沿水平方向取区间
        if let t = p.top, let b = p.bottom {
            let ht = b - t
            guard ht >= minH else { return nil }
            let runs = down
            var okCol = [Bool](repeating: false, count: w)
            for x in 0..<w { okCol[x] = Int(runs[t * w + x]) >= ht }
            guard let sp = OpaqueGrid.span(okCol, start: p.left, end: p.right, minLen: minW) else { return nil }
            return IRect(x0: sp.0, y0: t, x1: sp.1, y1: b)
        }
        let hasX = p.left != nil || p.right != nil
        let hasY = p.top != nil || p.bottom != nil

        if !hasX && !hasY { return bestFree(minW, minH) }

        // 只固定一条垂直边（左 / 右）：对各行的可用宽度做直方图
        if hasX && !hasY {
            var bars = [Int32](repeating: 0, count: h)
            if let l = p.left {
                let runs = right
                for y in 0..<h { bars[y] = runs[y * w + l] }
                guard let b = OpaqueGrid.histogramBest(bars, lenIsWidth: true, minLen: minW, minSpan: minH) else { return nil }
                return IRect(x0: l, y0: b.lo, x1: l + b.len, y1: b.hi)
            }
            let e = p.right!
            let runs = left
            for y in 0..<h { bars[y] = runs[y * w + e - 1] }
            guard let b = OpaqueGrid.histogramBest(bars, lenIsWidth: true, minLen: minW, minSpan: minH) else { return nil }
            return IRect(x0: e - b.len, y0: b.lo, x1: e, y1: b.hi)
        }

        // 只固定一条水平边（上 / 下）：对各列的可用高度做直方图
        if !hasX && hasY {
            var bars = [Int32](repeating: 0, count: w)
            if let t = p.top {
                let runs = down
                for x in 0..<w { bars[x] = runs[t * w + x] }
                guard let b = OpaqueGrid.histogramBest(bars, lenIsWidth: false, minLen: minH, minSpan: minW) else { return nil }
                return IRect(x0: b.lo, y0: t, x1: b.hi, y1: t + b.len)
            }
            let e = p.bottom!
            let runs = up
            for x in 0..<w { bars[x] = runs[(e - 1) * w + x] }
            guard let b = OpaqueGrid.histogramBest(bars, lenIsWidth: false, minLen: minH, minSpan: minW) else { return nil }
            return IRect(x0: b.lo, y0: e - b.len, x1: b.hi, y1: e)
        }

        // 固定一个角
        if let l = p.left {
            let runs = right
            if let t = p.top {
                guard let o = scanRows(runs, col: l, from: t, step: 1, minW: minW, minH: minH) else { return nil }
                return IRect(x0: l, y0: t, x1: l + o.len, y1: t + o.n)
            }
            let e = p.bottom!
            guard let o = scanRows(runs, col: l, from: e - 1, step: -1, minW: minW, minH: minH) else { return nil }
            return IRect(x0: l, y0: e - o.n, x1: l + o.len, y1: e)
        }
        let c = p.right!
        let runs = left
        if let t = p.top {
            guard let o = scanRows(runs, col: c - 1, from: t, step: 1, minW: minW, minH: minH) else { return nil }
            return IRect(x0: c - o.len, y0: t, x1: c, y1: t + o.n)
        }
        let e = p.bottom!
        guard let o = scanRows(runs, col: c - 1, from: e - 1, step: -1, minW: minW, minH: minH) else { return nil }
        return IRect(x0: c - o.len, y0: e - o.n, x1: c, y1: e)
    }
}

// MARK: - 裁剪求解

/// 不透明边界内的最优裁剪：可固定任意边（拖动时），其余边自动取最优；支持旋转校正后的画布。
/// 在粗网格上求解，再在像素级精确修边，保证结果矩形内没有透明像素。
final class CropSolver {
    let width: Int, height: Int
    let mask: [UInt8]
    private var identity: OpaqueGrid?
    private var rotated: (angle: Double, version: Int, grid: OpaqueGrid)?

    init(width: Int, height: Int, mask: [UInt8]) {
        self.width = width; self.height = height; self.mask = mask
    }

    private func grid(for rot: CanvasRotation, version: Int) -> OpaqueGrid {
        if rot.angle == 0 && rot.shift == nil {
            if let g = identity { return g }
            let g = OpaqueGrid.identity(mask: mask, w: width, h: height, maxCells: 2400)
            identity = g
            return g
        }
        if let c = rotated, c.angle == rot.angle, c.version == version { return c.grid }
        // 旋转时每次角度变化都要重建网格，取较粗的 900 格保证拖动手柄时实时
        let g = OpaqueGrid.rotated(rot, maxCells: 900)
        rotated = (rot.angle, version, g)
        return g
    }

    /// angle：旋转角；pins：需要固定的边（像素，含被拖动的和之前锁定的）；start：拖动开始时的裁剪（可行解，用于收缩被拖动的边）。
    /// 固定的边在像素级也放得下才算可行；放不下时沿「起点 → 目标」收回到可行范围的边缘，
    /// 锁定的边位置不变（起点与目标相同），所以实际收回的是被拖动的那条。
    /// 没有可行解返回 nil；没有固定任何边时总有结果。
    /// shift / shiftVersion：手动地平线校正的每列位移及其版本号（版本变了就重建网格）
    func bestCrop(angle: Double, pins: CropPins, start: IRect, minSize: Int, shift: [Float]? = nil, shiftVersion: Int = 0) -> IRect? {
        let rot = CanvasRotation(srcW: width, srcH: height, angle: angle, mask: mask, shift: shift)
        let g = grid(for: rot, version: shiftVersion)
        let q = g.q
        let minCellsW = max(1, (minSize + q - 1) / q)
        let minCellsH = max(1, (minSize + q - 1) / q)
        let whole = IRect(x0: 0, y0: 0, x1: rot.frameW, y1: rot.frameH)

        func clamped(_ v: Int, _ limit: Int) -> Int { min(max(v, 0), limit) }
        func cells(_ p: CropPins) -> CellPins {
            var c = CellPins()
            if let v = p.left { c.left = (clamped(v, rot.frameW) + q - 1) / q }
            if let v = p.top { c.top = (clamped(v, rot.frameH) + q - 1) / q }
            if let v = p.right { c.right = clamped(v, rot.frameW) / q }
            if let v = p.bottom { c.bottom = clamped(v, rot.frameH) / q }
            return c
        }
        /// 网格上是否放得下（便宜，用于粗扫）
        func cellSolve(_ p: CropPins) -> IRect? { g.best(cells(p), minW: minCellsW, minH: minCellsH) }
        /// 完整求解：网格求解 + 像素级修边；固定的边被修边移动（说明像素级放不下）则视为不可行
        func finish(_ p: CropPins) -> IRect? {
            guard let rc = cellSolve(p) else { return nil }
            var r = IRect(x0: rc.x0 * q, y0: rc.y0 * q, x1: rc.x1 * q, y1: rc.y1 * q)
            if let v = p.left { r.x0 = clamped(v, rot.frameW) }
            if let v = p.top { r.y0 = clamped(v, rot.frameH) }
            if let v = p.right { r.x1 = clamped(v, rot.frameW) }
            if let v = p.bottom { r.y1 = clamped(v, rot.frameH) }
            let out = refine(r, rot: rot, q: q, pinned: p, minSize: minSize)
            if let v = p.left, out.x0 != clamped(v, rot.frameW) { return nil }
            if let v = p.top, out.y0 != clamped(v, rot.frameH) { return nil }
            if let v = p.right, out.x1 != clamped(v, rot.frameW) { return nil }
            if let v = p.bottom, out.y1 != clamped(v, rot.frameH) { return nil }
            return out
        }

        if pins.isEmpty { return finish(pins) ?? whole }
        if let o = finish(pins) { return o }

        // 目标位置放不下：沿「起点 → 目标」先在网格上粗扫、二分，再逐步退到像素级也可行
        func lerp(_ a: Int, _ b: Int, _ t: Double) -> Int { a + Int((Double(b - a) * t).rounded()) }
        func at(_ t: Double) -> CropPins {
            var p = CropPins()
            if let v = pins.left { p.left = lerp(start.x0, v, t) }
            if let v = pins.right { p.right = lerp(start.x1, v, t) }
            if let v = pins.top { p.top = lerp(start.y0, v, t) }
            if let v = pins.bottom { p.bottom = lerp(start.y1, v, t) }
            return p
        }
        let steps = 40
        var prevT = 1.0
        var foundT: Double?
        for i in 1...steps {
            let t = 1 - Double(i) / Double(steps)
            if cellSolve(at(t)) != nil { foundT = t; break }
            prevT = t
        }
        guard var lo = foundT else { return nil }
        var hi = prevT
        for _ in 0..<8 {
            let mid = (lo + hi) / 2
            if cellSolve(at(mid)) != nil { lo = mid } else { hi = mid }
        }
        var t = lo
        for _ in 0..<60 {
            if let o = finish(at(t)) { return o }
            t -= 0.02
            if t < 0 { break }
        }
        return finish(at(0))
    }

    /// 像素级修边：先优先收未固定的边（防止无辜的固定边被先缩掉），仍有透明再退回收缩固定边；最后把未固定边外扩
    private func refine(_ r: IRect, rot: CanvasRotation, q: Int, pinned: CropPins, minSize: Int) -> IRect {
        var c = IRect(x0: max(r.x0, 0), y0: max(r.y0, 0), x1: min(r.x1, rot.frameW), y1: min(r.y1, rot.frameH))
        let cap = q + 2
        func shrinkEdges(allowPinned: Bool) {
            var n = 0
            if allowPinned || pinned.top == nil {
                n = 0; while n < cap && c.h > minSize && !rot.rowValid(c.y0, c.x0, c.x1) { c.y0 += 1; n += 1 }
            }
            if allowPinned || pinned.bottom == nil {
                n = 0; while n < cap && c.h > minSize && !rot.rowValid(c.y1 - 1, c.x0, c.x1) { c.y1 -= 1; n += 1 }
            }
            if allowPinned || pinned.left == nil {
                n = 0; while n < cap && c.w > minSize && !rot.colValid(c.x0, c.y0, c.y1) { c.x0 += 1; n += 1 }
            }
            if allowPinned || pinned.right == nil {
                n = 0; while n < cap && c.w > minSize && !rot.colValid(c.x1 - 1, c.y0, c.y1) { c.x1 -= 1; n += 1 }
            }
        }
        shrinkEdges(allowPinned: false)
        shrinkEdges(allowPinned: true)

        var n = 0
        if pinned.top == nil {
            n = 0
            while n < cap && c.y0 > 0 && rot.rowValid(c.y0 - 1, c.x0, c.x1) { c.y0 -= 1; n += 1 }
        }
        if pinned.bottom == nil {
            n = 0
            while n < cap && c.y1 < rot.frameH && rot.rowValid(c.y1, c.x0, c.x1) { c.y1 += 1; n += 1 }
        }
        if pinned.left == nil {
            n = 0
            while n < cap && c.x0 > 0 && rot.colValid(c.x0 - 1, c.y0, c.y1) { c.x0 -= 1; n += 1 }
        }
        if pinned.right == nil {
            n = 0
            while n < cap && c.x1 < rot.frameW && rot.colValid(c.x1, c.y0, c.y1) { c.x1 += 1; n += 1 }
        }
        return c
    }
}
