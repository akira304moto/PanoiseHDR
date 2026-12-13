import Foundation
import Metal
import simd

/// 向内核声明一段已消费完毕的大内存不再需要保留物理页（页面对齐的内部区间），便于内存紧张时立即回收
func madviseFree(_ ptr: UnsafeRawPointer, bytes: Int) {
    let ps = Int(sysconf(_SC_PAGESIZE))
    guard ps > 0, bytes >= ps else { return }
    let addr = Int(bitPattern: ptr)
    let start = (addr + ps - 1) & ~(ps - 1)
    let end = (addr + bytes) & ~(ps - 1)
    if end > start {
        _ = madvise(UnsafeMutableRawPointer(bitPattern: start)!, end - start, MADV_FREE)
    }
}

final class GPUExtra {
    static let shared: GPUExtra? = GPUExtra()

    let device: MTLDevice
    let queue: MTLCommandQueue

    // 1. 光流（金字塔 LK + 竖直高斯模糊）
    let flowDownP: MTLComputePipelineState
    let flowUpP: MTLComputePipelineState
    let flowGradP: MTLComputePipelineState
    let flowTensorP: MTLComputePipelineState
    let boxSumHP: MTLComputePipelineState
    let boxSumVP: MTLComputePipelineState
    let flowUpdateP: MTLComputePipelineState
    let median3P: MTLComputePipelineState
    let vertBlurP: MTLComputePipelineState

    // 2. 融合后处理（补洞、接缝羽化、金字塔重建）
    let holeDownP: MTLComputePipelineState
    let holeUpP: MTLComputePipelineState
    let featherHP: MTLComputePipelineState
    let featherVP: MTLComputePipelineState
    let normLevelP: MTLComputePipelineState
    let pyrUpAddP: MTLComputePipelineState

    // 3. HDR 亮度比与结果打包
    let hdrRatioP: MTLComputePipelineState
    let packResultP: MTLComputePipelineState

    private init?() {
        guard let base = GPUResampler.shared else { return nil }
        let d = base.device
        self.device = d
        self.queue = base.queue
        do {
            let opt = MTLCompileOptions()
            opt.mathMode = .safe
            let lib = try d.makeLibrary(source: GPUExtra.shaderSource, options: opt)
            func pso(_ name: String) throws -> MTLComputePipelineState {
                guard let fn = lib.makeFunction(name: name) else {
                    throw StitchError.message("Missing shader \(name)")
                }
                return try d.makeComputePipelineState(function: fn)
            }
            flowDownP = try pso("flowDownK")
            flowUpP = try pso("flowUpK")
            flowGradP = try pso("flowGradK")
            flowTensorP = try pso("flowTensorK")
            boxSumHP = try pso("boxSumHK")
            boxSumVP = try pso("boxSumVK")
            flowUpdateP = try pso("flowUpdateK")
            median3P = try pso("median3K")
            vertBlurP = try pso("vertBlurK")

            holeDownP = try pso("holeDownK")
            holeUpP = try pso("holeUpK")
            featherHP = try pso("featherHK")
            featherVP = try pso("featherVK")
            normLevelP = try pso("normLevelK")
            pyrUpAddP = try pso("pyrUpAddK")

            hdrRatioP = try pso("hdrRatioK")
            packResultP = try pso("packResultK")
        } catch {
            return nil
        }
    }

    private func bufFloats(_ count: Int) -> MTLBuffer? {
        device.makeBuffer(length: max(count, 1) * MemoryLayout<Float>.stride, options: .storageModeShared)
    }

    private func bufCopy<T>(_ arr: [T]) -> MTLBuffer? {
        guard !arr.isEmpty else {
            return device.makeBuffer(length: 16, options: .storageModeShared)
        }
        return arr.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
        }
    }

    // MARK: - 光流（rawFlow & verticalBlur）

    func rawFlow(_ I0: [Float], _ V0: [Float], _ I1: [Float], _ V1: [Float], w: Int, h: Int) -> ([Float], [Float], [Float])? {
        guard w >= 2, h >= 2 else { return nil }
        var dims: [(w: Int, h: Int)] = [(w, h)]
        while dims.count < 6 {
            let p = dims.last!
            if min(p.w, p.h) < 48 { break }
            dims.append((p.w / 2, p.h / 2))
        }
        let nL = dims.count
        guard let bI0_0 = bufCopy(I0), let bV0_0 = bufCopy(V0),
              let bI1_0 = bufCopy(I1), let bV1_0 = bufCopy(V1) else { return nil }

        var i0s: [MTLBuffer] = [bI0_0], v0s: [MTLBuffer] = [bV0_0]
        var i1s: [MTLBuffer] = [bI1_0], v1s: [MTLBuffer] = [bV1_0]
        for l in 1..<nL {
            let n = dims[l].w * dims[l].h
            guard let a = bufFloats(n), let am = bufFloats(n),
                  let b = bufFloats(n), let bm = bufFloats(n) else { return nil }
            i0s.append(a); v0s.append(am); i1s.append(b); v1s.append(bm)
        }

        let maxN = w * h
        guard let uBufA = bufFloats(maxN), let vBufA = bufFloats(maxN),
              let uBufB = bufFloats(maxN), let vBufB = bufFloats(maxN),
              let ixBuf = bufFloats(maxN), let iyBuf = bufFloats(maxN),
              let datBuf = bufFloats(5 * maxN), let tmpBuf = bufFloats(5 * maxN), let boxBuf = bufFloats(5 * maxN),
              let eigBuf = bufFloats(maxN),
              let cb = queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else { return nil }

        let coarseN = dims[nL - 1].w * dims[nL - 1].h
        uBufA.contents().initializeMemory(as: Float.self, repeating: 0, count: coarseN)
        vBufA.contents().initializeMemory(as: Float.self, repeating: 0, count: coarseN)

        let tg = MTLSize(width: 16, height: 16, depth: 1)

        struct DownP { var pw, ph, w2, h2: Int32 }
        for l in 1..<nL {
            let pw = dims[l - 1].w, ph = dims[l - 1].h
            let w2 = dims[l].w, h2 = dims[l].h
            var p = DownP(pw: Int32(pw), ph: Int32(ph), w2: Int32(w2), h2: Int32(h2))
            enc.setComputePipelineState(flowDownP)
            enc.setBytes(&p, length: MemoryLayout<DownP>.stride, index: 0)
            enc.setBuffer(i0s[l - 1], offset: 0, index: 1)
            enc.setBuffer(v0s[l - 1], offset: 0, index: 2)
            enc.setBuffer(i0s[l], offset: 0, index: 3)
            enc.setBuffer(v0s[l], offset: 0, index: 4)
            enc.dispatchThreads(MTLSize(width: w2, height: h2, depth: 1), threadsPerThreadgroup: tg)

            enc.setBuffer(i1s[l - 1], offset: 0, index: 1)
            enc.setBuffer(v1s[l - 1], offset: 0, index: 2)
            enc.setBuffer(i1s[l], offset: 0, index: 3)
            enc.setBuffer(v1s[l], offset: 0, index: 4)
            enc.dispatchThreads(MTLSize(width: w2, height: h2, depth: 1), threadsPerThreadgroup: tg)
        }

        struct UpP { var pw, ph, lw, lh: Int32 }
        struct DimP { var w, h, rad, planes: Int32 }
        struct UpdP { var w, h, computeEig, pad: Int32; var lambda: Float }

        var curU = uBufA, curV = vBufA, altU = uBufB, altV = vBufB
        for li in stride(from: nL - 1, through: 0, by: -1) {
            let lw = dims[li].w, lh = dims[li].h
            if li < nL - 1 {
                var up = UpP(pw: Int32(dims[li + 1].w), ph: Int32(dims[li + 1].h), lw: Int32(lw), lh: Int32(lh))
                enc.setComputePipelineState(flowUpP)
                enc.setBytes(&up, length: MemoryLayout<UpP>.stride, index: 0)
                enc.setBuffer(curU, offset: 0, index: 1)
                enc.setBuffer(curV, offset: 0, index: 2)
                enc.setBuffer(altU, offset: 0, index: 3)
                enc.setBuffer(altV, offset: 0, index: 4)
                enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 1), threadsPerThreadgroup: tg)
                swap(&curU, &altU); swap(&curV, &altV)
            }

            var dp = DimP(w: Int32(lw), h: Int32(lh), rad: 8, planes: 5)
            enc.setComputePipelineState(flowGradP)
            enc.setBytes(&dp, length: MemoryLayout<DimP>.stride, index: 0)
            enc.setBuffer(i0s[li], offset: 0, index: 1)
            enc.setBuffer(ixBuf, offset: 0, index: 2)
            enc.setBuffer(iyBuf, offset: 0, index: 3)
            enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 1), threadsPerThreadgroup: tg)

            for it in 0..<5 {
                enc.setComputePipelineState(flowTensorP)
                enc.setBytes(&dp, length: MemoryLayout<DimP>.stride, index: 0)
                enc.setBuffer(i0s[li], offset: 0, index: 1)
                enc.setBuffer(v0s[li], offset: 0, index: 2)
                enc.setBuffer(i1s[li], offset: 0, index: 3)
                enc.setBuffer(v1s[li], offset: 0, index: 4)
                enc.setBuffer(ixBuf, offset: 0, index: 5)
                enc.setBuffer(iyBuf, offset: 0, index: 6)
                enc.setBuffer(curU, offset: 0, index: 7)
                enc.setBuffer(curV, offset: 0, index: 8)
                enc.setBuffer(datBuf, offset: 0, index: 9)
                enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 1), threadsPerThreadgroup: tg)

                enc.setComputePipelineState(boxSumHP)
                enc.setBytes(&dp, length: MemoryLayout<DimP>.stride, index: 0)
                enc.setBuffer(datBuf, offset: 0, index: 1)
                enc.setBuffer(tmpBuf, offset: 0, index: 2)
                enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 5), threadsPerThreadgroup: tg)

                enc.setComputePipelineState(boxSumVP)
                enc.setBytes(&dp, length: MemoryLayout<DimP>.stride, index: 0)
                enc.setBuffer(tmpBuf, offset: 0, index: 1)
                enc.setBuffer(boxBuf, offset: 0, index: 2)
                enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 5), threadsPerThreadgroup: tg)

                var upd = UpdP(w: Int32(lw), h: Int32(lh), computeEig: (it == 4 && li == 0) ? 1 : 0, pad: 0, lambda: 2e-4)
                enc.setComputePipelineState(flowUpdateP)
                enc.setBytes(&upd, length: MemoryLayout<UpdP>.stride, index: 0)
                enc.setBuffer(boxBuf, offset: 0, index: 1)
                enc.setBuffer(curU, offset: 0, index: 2)
                enc.setBuffer(curV, offset: 0, index: 3)
                enc.setBuffer(eigBuf, offset: 0, index: 4)
                enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 1), threadsPerThreadgroup: tg)

                if it == 4 && lw >= 3 && lh >= 3 {
                    enc.setComputePipelineState(median3P)
                    enc.setBytes(&dp, length: MemoryLayout<DimP>.stride, index: 0)
                    enc.setBuffer(curU, offset: 0, index: 1)
                    enc.setBuffer(altU, offset: 0, index: 2)
                    enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 1), threadsPerThreadgroup: tg)

                    enc.setBuffer(curV, offset: 0, index: 1)
                    enc.setBuffer(altV, offset: 0, index: 2)
                    enc.dispatchThreads(MTLSize(width: lw, height: lh, depth: 1), threadsPerThreadgroup: tg)
                    swap(&curU, &altU); swap(&curV, &altV)
                }
            }
        }

        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { return nil }

        let uOut = Array(UnsafeBufferPointer(start: curU.contents().assumingMemoryBound(to: Float.self), count: maxN))
        let vOut = Array(UnsafeBufferPointer(start: curV.contents().assumingMemoryBound(to: Float.self), count: maxN))
        let eOut = Array(UnsafeBufferPointer(start: eigBuf.contents().assumingMemoryBound(to: Float.self), count: maxN))
        return (uOut, vOut, eOut)
    }

    func verticalBlur(_ a: [Float], w: Int, h: Int, sigma: Float, maxRadius: Int = 500) -> [Float]? {
        guard w > 0, h > 0, sigma > 0 else { return a }
        let r = min(Int(ceil(3 * sigma)), maxRadius)
        var k = [Float](repeating: 0, count: 2 * r + 1)
        for i in -r...r { k[i + r] = expf(-Float(i * i) / (2 * sigma * sigma)) }
        guard let aBuf = bufCopy(a), let kBuf = bufCopy(k), let oBuf = bufFloats(w * h),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        struct VBP { var w, h, r, pad: Int32 }
        var p = VBP(w: Int32(w), h: Int32(h), r: Int32(r), pad: 0)
        enc.setComputePipelineState(vertBlurP)
        enc.setBytes(&p, length: MemoryLayout<VBP>.stride, index: 0)
        enc.setBuffer(aBuf, offset: 0, index: 1)
        enc.setBuffer(kBuf, offset: 0, index: 2)
        enc.setBuffer(oBuf, offset: 0, index: 3)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { return nil }
        return Array(UnsafeBufferPointer(start: oBuf.contents().assumingMemoryBound(to: Float.self), count: w * h))
    }

    // MARK: - 融合后处理（补洞、接缝羽化、金字塔重建）

    func fillHoles(data: MTLBuffer, channels nc: Int, valid: MTLBuffer, w: Int, h: Int) -> Bool {
        if w < 2 || h < 2 { return true }
        return autoreleasepool {
            var dims: [(w: Int, h: Int)] = [(w, h)]
            while true {
                let p = dims.last!
                if p.w < 2 || p.h < 2 { break }
                dims.append(((p.w + 1) / 2, (p.h + 1) / 2))
            }
            let nL = dims.count
            if nL < 2 { return true }
            var dBufs: [MTLBuffer] = [data], vBufs: [MTLBuffer] = [valid]
            for l in 1..<nL {
                let pl = dims[l].w * dims[l].h
                guard let db = bufFloats(pl * nc), let vb = bufFloats(pl) else { return false }
                dBufs.append(db); vBufs.append(vb)
            }
            guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
            let tg = MTLSize(width: 16, height: 16, depth: 1)
            struct HoleP { var w, h, w2, h2, nc: Int32 }
            for l in 0..<(nL - 1) {
                var p = HoleP(w: Int32(dims[l].w), h: Int32(dims[l].h), w2: Int32(dims[l + 1].w), h2: Int32(dims[l + 1].h), nc: Int32(nc))
                enc.setComputePipelineState(holeDownP)
                enc.setBytes(&p, length: MemoryLayout<HoleP>.stride, index: 0)
                enc.setBuffer(dBufs[l], offset: 0, index: 1)
                enc.setBuffer(vBufs[l], offset: 0, index: 2)
                enc.setBuffer(dBufs[l + 1], offset: 0, index: 3)
                enc.setBuffer(vBufs[l + 1], offset: 0, index: 4)
                enc.dispatchThreads(MTLSize(width: dims[l + 1].w, height: dims[l + 1].h, depth: 1), threadsPerThreadgroup: tg)
            }
            for l in stride(from: nL - 2, through: 0, by: -1) {
                var p = HoleP(w: Int32(dims[l].w), h: Int32(dims[l].h), w2: Int32(dims[l + 1].w), h2: Int32(dims[l + 1].h), nc: Int32(nc))
                enc.setComputePipelineState(holeUpP)
                enc.setBytes(&p, length: MemoryLayout<HoleP>.stride, index: 0)
                enc.setBuffer(dBufs[l + 1], offset: 0, index: 1)
                enc.setBuffer(vBufs[l], offset: 0, index: 2)
                enc.setBuffer(dBufs[l], offset: 0, index: 3)
                enc.dispatchThreads(MTLSize(width: dims[l].w, height: dims[l].h, depth: 1), threadsPerThreadgroup: tg)
            }
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            return cb.status == .completed
        }
    }

    func featherSeamMask(mask: MTLBuffer, valid: MTLBuffer, w: Int, h: Int, radius r: Int) -> Bool {
        guard w > 0, h > 0, r > 0 else { return true }
        return autoreleasepool {
            guard let tmp = bufFloats(w * h),
                  let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
            let tg = MTLSize(width: 16, height: 16, depth: 1)
            struct FeaP { var w, h, r, applyValid: Int32 }
            for pass in 0..<2 {
                var hp = FeaP(w: Int32(w), h: Int32(h), r: Int32(r), applyValid: 0)
                enc.setComputePipelineState(featherHP)
                enc.setBytes(&hp, length: MemoryLayout<FeaP>.stride, index: 0)
                enc.setBuffer(mask, offset: 0, index: 1)
                enc.setBuffer(tmp, offset: 0, index: 2)
                enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: tg)

                var vp = FeaP(w: Int32(w), h: Int32(h), r: Int32(r), applyValid: pass == 1 ? 1 : 0)
                enc.setComputePipelineState(featherVP)
                enc.setBytes(&vp, length: MemoryLayout<FeaP>.stride, index: 0)
                enc.setBuffer(tmp, offset: 0, index: 1)
                enc.setBuffer(valid, offset: 0, index: 2)
                enc.setBuffer(mask, offset: 0, index: 3)
                enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: tg)
            }
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            return cb.status == .completed
        }
    }

    func reconstructPyramid(acc: [SharedFloats?], wsum: [SharedFloats?], dims: [(w: Int, h: Int)], levels: Int, channels nc: Int) -> Bool {
        guard acc.allSatisfy({ $0?.mtl != nil }), wsum.allSatisfy({ $0?.mtl != nil }),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        struct NormP { var w, h, n, nc: Int32 }
        for l in 0...levels {
            let w = dims[l].w, h = dims[l].h
            var p = NormP(w: Int32(w), h: Int32(h), n: Int32(w * h), nc: Int32(nc))
            enc.setComputePipelineState(normLevelP)
            enc.setBytes(&p, length: MemoryLayout<NormP>.stride, index: 0)
            enc.setBuffer(acc[l]!.mtl!, offset: 0, index: 1)
            enc.setBuffer(wsum[l]!.mtl!, offset: 0, index: 2)
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: tg)
        }
        struct UpAddP { var w, h, ws, hs, dstPlane, srcPlane: Int32 }
        for l in stride(from: levels - 1, through: 0, by: -1) {
            let (w, h) = dims[l], (ws, hs) = dims[l + 1]
            var p = UpAddP(w: Int32(w), h: Int32(h), ws: Int32(ws), hs: Int32(hs), dstPlane: Int32(w * h), srcPlane: Int32(ws * hs))
            enc.setComputePipelineState(pyrUpAddP)
            enc.setBytes(&p, length: MemoryLayout<UpAddP>.stride, index: 0)
            enc.setBuffer(acc[l + 1]!.mtl!, offset: 0, index: 1)
            enc.setBuffer(acc[l]!.mtl!, offset: 0, index: 2)
            enc.dispatchThreads(MTLSize(width: w, height: h, depth: nc), threadsPerThreadgroup: tg)
        }
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return cb.status == .completed
    }

    // MARK: - HDR 亮度比与结果打包

    func hdrRatioTile(sdrBuf: MTLBuffer, hdrRgba: UnsafePointer<Float>, rField: [Float],
                      w: Int, h: Int, y0: Int, th: Int, hdrEps: Float) -> Bool {
        autoreleasepool {
            guard let rgbaBuf = device.makeBuffer(bytes: hdrRgba, length: max(w * th * 4, 1) * 4, options: .storageModeShared),
                  let rfBuf = bufCopy(rField),
                  let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
            struct HdrP { var w, h, y0, th, pl, hasRF, gx, gy: Int32; var eps: Float }
            var p = HdrP(w: Int32(w), h: Int32(h), y0: Int32(y0), th: Int32(th), pl: Int32(w * h),
                         hasRF: rField.isEmpty ? 0 : 1, gx: Int32(gainGridX), gy: Int32(gainGridY), eps: hdrEps)
            enc.setComputePipelineState(hdrRatioP)
            enc.setBytes(&p, length: MemoryLayout<HdrP>.stride, index: 0)
            enc.setBuffer(sdrBuf, offset: 0, index: 1)
            enc.setBuffer(rgbaBuf, offset: 0, index: 2)
            enc.setBuffer(rfBuf, offset: 0, index: 3)
            enc.dispatchThreads(MTLSize(width: w, height: th, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            return cb.status == .completed
        }
    }

    func packResult(blended: MTLBuffer, outW: Int, outH: Int, W: Int, hasHDR: Bool) -> (sdr: [[UInt16]], hdrRatio: [UInt16]?)? {
        guard outW > 0, outH > 0 else { return nil }
        let opl = outW * outH, cpl = W * outH
        let stripH = min(outH, 512)
        let maxTilePl = outW * stripH
        guard let outBuf = device.makeBuffer(length: max(maxTilePl, 1) * 2, options: .storageModeShared) else { return nil }

        struct PackP { var outW, W, y0, th, srcOff, mode: Int32 }
        let op = outBuf.contents().assumingMemoryBound(to: UInt16.self)
        let tg = MTLSize(width: 16, height: 16, depth: 1)

        func packPlane(srcOff: Int, mode: Int32) -> [UInt16]? {
            var plane = [UInt16](unsafeUninitializedCapacity: opl) { _, count in count = opl }
            for y0 in stride(from: 0, to: outH, by: stripH) {
                let th = min(stripH, outH - y0)
                let tilePl = outW * th
                let ok: Bool = autoreleasepool {
                    guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return false }
                    var p = PackP(outW: Int32(outW), W: Int32(W), y0: Int32(y0), th: Int32(th), srcOff: Int32(srcOff), mode: mode)
                    enc.setComputePipelineState(packResultP)
                    enc.setBytes(&p, length: MemoryLayout<PackP>.stride, index: 0)
                    enc.setBuffer(blended, offset: 0, index: 1)
                    enc.setBuffer(outBuf, offset: 0, index: 2)
                    enc.dispatchThreads(MTLSize(width: outW, height: th, depth: 1), threadsPerThreadgroup: tg)
                    enc.endEncoding()
                    cb.commit()
                    cb.waitUntilCompleted()
                    return cb.status == .completed
                }
                guard ok else { return nil }
                plane.withUnsafeMutableBufferPointer { dst in
                    _ = memcpy(dst.baseAddress! + y0 * outW, op, tilePl * 2)
                }
            }
            madviseFree(blended.contents().advanced(by: srcOff * 4), bytes: cpl * 4)
            return plane
        }

        var sdr: [[UInt16]] = []
        sdr.reserveCapacity(3)
        for c in 0..<3 {
            guard let p = packPlane(srcOff: c * cpl, mode: 0) else { return nil }
            sdr.append(p)
        }
        var hdrRatio: [UInt16]? = nil
        if hasHDR {
            guard let r = packPlane(srcOff: 3 * cpl, mode: 1) else { return nil }
            hdrRatio = r
        }
        return (sdr, hdrRatio)
    }

    // MARK: - Metal Shader Source

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    constant float LUMA_R = 0.2289746f;
    constant float LUMA_G = 0.6917385f;
    constant float LUMA_B = 0.0792869f;

    static inline float tfDecF(float v) {
        float a = fabs(v);
        float r = a <= 0.04045f ? a / 12.92f : pow((a + 0.055f) / 1.055f, 2.4f);
        return v < 0.0f ? -r : r;
    }

    static inline float bilinearSample(device const float *a, int w, int h, float x, float y) {
        float xc = clamp(x, 0.0f, float(w - 1));
        float yc = clamp(y, 0.0f, float(h - 1));
        int x0 = min(int(xc), w - 1), y0 = min(int(yc), h - 1);
        int x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1);
        float fx = xc - float(x0), fy = yc - float(y0);
        return (a[y0 * w + x0] * (1.0f - fx) + a[y0 * w + x1] * fx) * (1.0f - fy) +
               (a[y1 * w + x0] * (1.0f - fx) + a[y1 * w + x1] * fx) * fy;
    }

    // ---- 1. Optical Flow ----

    struct DownP { int pw, ph, w2, h2; };
    kernel void flowDownK(constant DownP &P [[buffer(0)]],
                          device const float *a [[buffer(1)]],
                          device const float *m [[buffer(2)]],
                          device float *o [[buffer(3)]],
                          device float *om [[buffer(4)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w2 || y >= P.h2) return;
        float s = 0.0f, c = 0.0f;
        for (int dy = 0; dy < 2; dy++) {
            for (int dx = 0; dx < 2; dx++) {
                int k = (2 * y + dy) * P.pw + (2 * x + dx);
                s += a[k] * m[k];
                c += m[k];
            }
        }
        int dst = y * P.w2 + x;
        if (c > 0.0f) { o[dst] = s / c; om[dst] = (c >= 3.0f) ? 1.0f : 0.0f; }
        else { o[dst] = 0.0f; om[dst] = 0.0f; }
    }

    struct UpP { int pw, ph, lw, lh; };
    kernel void flowUpK(constant UpP &P [[buffer(0)]],
                        device const float *ou [[buffer(1)]],
                        device const float *ov [[buffer(2)]],
                        device float *nu [[buffer(3)]],
                        device float *nv [[buffer(4)]],
                        uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.lw || y >= P.lh) return;
        float sx = min(float(x) * 0.5f, float(P.pw - 1));
        float sy = min(float(y) * 0.5f, float(P.ph - 1));
        int dst = y * P.lw + x;
        nu[dst] = 2.0f * bilinearSample(ou, P.pw, P.ph, sx, sy);
        nv[dst] = 2.0f * bilinearSample(ov, P.pw, P.ph, sx, sy);
    }

    struct DimP { int w, h, rad, planes; };
    kernel void flowGradK(constant DimP &P [[buffer(0)]],
                          device const float *i0 [[buffer(1)]],
                          device float *gx [[buffer(2)]],
                          device float *gy [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int k = y * P.w + x;
        if (x > 0 && x < P.w - 1 && y > 0 && y < P.h - 1) {
            gx[k] = (i0[k + 1] - i0[k - 1]) * 0.5f;
            gy[k] = (i0[k + P.w] - i0[k - P.w]) * 0.5f;
        } else {
            gx[k] = 0.0f; gy[k] = 0.0f;
        }
    }

    kernel void flowTensorK(constant DimP &P [[buffer(0)]],
                            device const float *i0 [[buffer(1)]],
                            device const float *v0 [[buffer(2)]],
                            device const float *i1 [[buffer(3)]],
                            device const float *v1 [[buffer(4)]],
                            device const float *ix [[buffer(5)]],
                            device const float *iy [[buffer(6)]],
                            device const float *u [[buffer(7)]],
                            device const float *v [[buffer(8)]],
                            device float *dat [[buffer(9)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int N = P.w * P.h, k = y * P.w + x;
        float a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0;
        if (v0[k] > 0.0f) {
            float sx = float(x) + u[k], sy = float(y) + v[k];
            if (sx >= 0.0f && sy >= 0.0f && sx <= float(P.w - 1) && sy <= float(P.h - 1)) {
                if (bilinearSample(v1, P.w, P.h, sx, sy) > 0.99f) {
                    float it_ = bilinearSample(i1, P.w, P.h, sx, sy) - i0[k];
                    float gx = ix[k], gy = iy[k];
                    a11 = gx * gx; a12 = gx * gy; a22 = gy * gy;
                    b1 = gx * it_; b2 = gy * it_;
                }
            }
        }
        dat[k] = a11; dat[N + k] = a12; dat[2 * N + k] = a22;
        dat[3 * N + k] = b1; dat[4 * N + k] = b2;
    }

    kernel void boxSumHK(constant DimP &P [[buffer(0)]],
                         device const float *src [[buffer(1)]],
                         device float *dst [[buffer(2)]],
                         uint3 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y), p = int(gid.z);
        if (x >= P.w || y >= P.h || p >= P.planes) return;
        int pl = P.w * P.h;
        device const float *row = src + p * pl + y * P.w;
        int x0 = max(0, x - P.rad), x1 = min(P.w - 1, x + P.rad);
        float s = 0.0f;
        for (int xx = x0; xx <= x1; xx++) s += row[xx];
        dst[p * pl + y * P.w + x] = s;
    }

    kernel void boxSumVK(constant DimP &P [[buffer(0)]],
                         device const float *src [[buffer(1)]],
                         device float *dst [[buffer(2)]],
                         uint3 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y), p = int(gid.z);
        if (x >= P.w || y >= P.h || p >= P.planes) return;
        int pl = P.w * P.h;
        device const float *base = src + p * pl;
        int y0 = max(0, y - P.rad), y1 = min(P.h - 1, y + P.rad);
        float s = 0.0f;
        for (int yy = y0; yy <= y1; yy++) s += base[yy * P.w + x];
        dst[p * pl + y * P.w + x] = s;
    }

    struct UpdP { int w, h, computeEig, pad; float lambda; };
    kernel void flowUpdateK(constant UpdP &P [[buffer(0)]],
                            device const float *box [[buffer(1)]],
                            device float *U [[buffer(2)]],
                            device float *V [[buffer(3)]],
                            device float *E [[buffer(4)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int N = P.w * P.h, k = y * P.w + x;
        float a11 = box[k], a12 = box[N + k], a22 = box[2 * N + k], b1 = box[3 * N + k], b2 = box[4 * N + k];
        float A = a11 + P.lambda, B = a12, D = a22 + P.lambda;
        float det = A * D - B * B;
        if (det > 1e-12f) {
            float du = -(D * b1 - B * b2) / det;
            float dv = -(-B * b1 + A * b2) / det;
            U[k] += clamp(du, -2.0f, 2.0f);
            V[k] += clamp(dv, -2.0f, 2.0f);
            if (P.computeEig != 0) {
                float tr = (a11 + a22) * 0.5f, dd = (a11 - a22) * 0.5f;
                E[k] = tr - sqrt(dd * dd + a12 * a12);
            }
        } else if (P.computeEig != 0) {
            E[k] = 0.0f;
        }
    }

    static inline void cswap(thread float &a, thread float &b) {
        if (a > b) { float t = a; a = b; b = t; }
    }
    kernel void median3K(constant DimP &P [[buffer(0)]],
                         device const float *src [[buffer(1)]],
                         device float *dst [[buffer(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int k = y * P.w + x;
        if (x == 0 || y == 0 || x == P.w - 1 || y == P.h - 1) { dst[k] = src[k]; return; }
        int r0 = (y - 1) * P.w + x, r1 = y * P.w + x, r2 = (y + 1) * P.w + x;
        float p0 = src[r0 - 1], p1 = src[r0], p2 = src[r0 + 1];
        float p3 = src[r1 - 1], p4 = src[r1], p5 = src[r1 + 1];
        float p6 = src[r2 - 1], p7 = src[r2], p8 = src[r2 + 1];
        cswap(p1, p2); cswap(p4, p5); cswap(p7, p8); cswap(p0, p1); cswap(p3, p4); cswap(p6, p7);
        cswap(p1, p2); cswap(p4, p5); cswap(p7, p8); cswap(p0, p3); cswap(p5, p8); cswap(p4, p7);
        cswap(p3, p6); cswap(p1, p4); cswap(p2, p5); cswap(p4, p7); cswap(p4, p2); cswap(p6, p4);
        cswap(p4, p2);
        dst[k] = p4;
    }

    struct VBP { int w, h, r, pad; };
    kernel void vertBlurK(constant VBP &P [[buffer(0)]],
                          device const float *a [[buffer(1)]],
                          device const float *k [[buffer(2)]],
                          device float *o [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int y0 = max(0, y - P.r), y1 = min(P.h - 1, y + P.r);
        float s = 0.0f, ws = 0.0f;
        for (int yy = y0; yy <= y1; yy++) {
            float wt = k[yy - y + P.r];
            s += a[yy * P.w + x] * wt;
            ws += wt;
        }
        o[y * P.w + x] = ws > 0.0f ? s / ws : 0.0f;
    }

    // ---- 2. Hole Fill, Feather, Pyramid Reconstruct ----

    struct HoleP { int w, h, w2, h2, nc; };
    kernel void holeDownK(constant HoleP &P [[buffer(0)]],
                          device const float *D [[buffer(1)]],
                          device const float *V [[buffer(2)]],
                          device float *S [[buffer(3)]],
                          device float *SV [[buffer(4)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w2 || y >= P.h2) return;
        int pl = P.w * P.h, pl2 = P.w2 * P.h2;
        float ws = 0.0f;
        float acc[4] = {0, 0, 0, 0};
        for (int dy = 0; dy < 2; dy++) {
            int yy = 2 * y + dy;
            if (yy >= P.h) continue;
            for (int dx = 0; dx < 2; dx++) {
                int xx = 2 * x + dx;
                if (xx >= P.w) continue;
                float v = V[yy * P.w + xx];
                if (v > 0.0f) {
                    ws += v;
                    for (int c = 0; c < P.nc; c++) acc[c] += v * D[c * pl + yy * P.w + xx];
                }
            }
        }
        int dst = y * P.w2 + x;
        if (ws > 0.0f) {
            for (int c = 0; c < P.nc; c++) S[c * pl2 + dst] = acc[c] / ws;
            SV[dst] = 1.0f;
        } else {
            for (int c = 0; c < P.nc; c++) S[c * pl2 + dst] = 0.0f;
            SV[dst] = 0.0f;
        }
    }

    kernel void holeUpK(constant HoleP &P [[buffer(0)]],
                        device const float *S [[buffer(1)]],
                        device const float *V [[buffer(2)]],
                        device float *D [[buffer(3)]],
                        uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int idx = y * P.w + x;
        if (V[idx] > 0.0f) return;
        int pl = P.w * P.h, pl2 = P.w2 * P.h2;
        float fx = clamp((float(x) + 0.5f) * 0.5f - 0.5f, 0.0f, float(P.w2 - 1));
        float fy = clamp((float(y) + 0.5f) * 0.5f - 0.5f, 0.0f, float(P.h2 - 1));
        for (int c = 0; c < P.nc; c++) {
            D[c * pl + idx] = bilinearSample(S + c * pl2, P.w2, P.h2, fx, fy);
        }
    }

    struct FeaP { int w, h, r, applyValid; };
    kernel void featherHK(constant FeaP &P [[buffer(0)]],
                          device const float *src [[buffer(1)]],
                          device float *dst [[buffer(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int x0 = max(0, x - P.r), x1 = min(P.w - 1, x + P.r);
        device const float *row = src + y * P.w;
        float s = 0.0f;
        for (int xx = x0; xx <= x1; xx++) s += row[xx];
        dst[y * P.w + x] = s / float(x1 - x0 + 1);
    }

    kernel void featherVK(constant FeaP &P [[buffer(0)]],
                          device const float *src [[buffer(1)]],
                          device const float *V [[buffer(2)]],
                          device float *dst [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int idx = y * P.w + x;
        if (P.applyValid != 0 && V[idx] <= 0.0f) { dst[idx] = 0.0f; return; }
        int y0 = max(0, y - P.r), y1 = min(P.h - 1, y + P.r);
        float s = 0.0f;
        for (int yy = y0; yy <= y1; yy++) s += src[yy * P.w + x];
        dst[idx] = s / float(y1 - y0 + 1);
    }

    struct NormP { int w, h, n, nc; };
    kernel void normLevelK(constant NormP &P [[buffer(0)]],
                           device float *A [[buffer(1)]],
                           device const float *WS [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y);
        if (x >= P.w || y >= P.h) return;
        int i = y * P.w + x;
        float s = WS[i];
        float inv = s > 1e-8f ? 1.0f / s : 0.0f;
        for (int c = 0; c < P.nc; c++) A[c * P.n + i] *= inv;
    }

    static inline float upH2(device const float *row, int X, int ws) {
        if ((X & 1) == 0) {
            int j = X / 2;
            return (row[max(j - 1, 0)] + 6.0f * row[j] + row[min(j + 1, ws - 1)]) * 0.125f;
        }
        int j = (X - 1) / 2;
        return (row[j] + row[min(j + 1, ws - 1)]) * 0.5f;
    }

    struct UpAddP { int w, h, ws, hs, dstPlane, srcPlane; };
    kernel void pyrUpAddK(constant UpAddP &P [[buffer(0)]],
                          device const float *U [[buffer(1)]],
                          device float *D [[buffer(2)]],
                          uint3 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), y = int(gid.y), c = int(gid.z);
        if (x >= P.w || y >= P.h) return;
        device const float *S = U + c * P.srcPlane;
        float u;
        if ((y & 1) == 0) {
            int i = y / 2;
            u = (upH2(S + max(i - 1, 0) * P.ws, x, P.ws) +
                 6.0f * upH2(S + i * P.ws, x, P.ws) +
                 upH2(S + min(i + 1, P.hs - 1) * P.ws, x, P.ws)) * 0.125f;
        } else {
            int i = (y - 1) / 2;
            u = (upH2(S + i * P.ws, x, P.ws) +
                 upH2(S + min(i + 1, P.hs - 1) * P.ws, x, P.ws)) * 0.5f;
        }
        D[c * P.dstPlane + y * P.w + x] += u;
    }

    // ---- 3. HDR Ratio & Result Packing ----

    struct HdrP { int w, h, y0, th, pl, hasRF, gx, gy; float eps; };
    kernel void hdrRatioK(constant HdrP &P [[buffer(0)]],
                          device float *D [[buffer(1)]],
                          device const float *R [[buffer(2)]],
                          device const float *rf [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), ty = int(gid.y);
        if (x >= P.w || ty >= P.th) return;
        int y = P.y0 + ty;
        int i = y * P.w + x;
        int q = (ty * P.w + x) * 4;
        float yh = LUMA_R * max(R[q], 0.0f) + LUMA_G * max(R[q + 1], 0.0f) + LUMA_B * max(R[q + 2], 0.0f);
        float ys = LUMA_R * tfDecF(D[i]) + LUMA_G * tfDecF(D[P.pl + i]) + LUMA_B * tfDecF(D[2 * P.pl + i]);
        float r = log2((yh + P.eps) / (max(ys, 0.0f) + P.eps));
        if (P.hasRF != 0) {
            float u = clamp(float(x) / float(max(P.w - 1, 1)), 0.0f, 1.0f) * float(P.gx - 1);
            float v = clamp(float(y) / float(max(P.h - 1, 1)), 0.0f, 1.0f) * float(P.gy - 1);
            int x0 = min(int(u), P.gx - 2), y0 = min(int(v), P.gy - 2);
            float tx = u - float(x0), tyf = v - float(y0);
            int bi = y0 * P.gx + x0;
            float g = (rf[bi] * (1.0f - tx) + rf[bi + 1] * tx) * (1.0f - tyf) +
                      (rf[bi + P.gx] * (1.0f - tx) + rf[bi + P.gx + 1] * tx) * tyf;
            r += g / log(2.0f);
        }
        D[3 * P.pl + i] = max(0.0f, r);
    }

    struct PackP { int outW, W, y0, th, srcOff, mode; };
    kernel void packResultK(constant PackP &P [[buffer(0)]],
                            device const float *R [[buffer(1)]],
                            device ushort *out [[buffer(2)]],
                            uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), ty = int(gid.y);
        if (x >= P.outW || ty >= P.th) return;
        int src = P.srcOff + (P.y0 + ty) * P.W + x;
        int dst = ty * P.outW + x;
        float v = R[src];
        if (P.mode == 0) {
            out[dst] = ushort(clamp(v, 0.0f, 1.0f) * 65535.0f + 0.5f);
        } else {
            out[dst] = as_type<ushort>(half(clamp(v, 0.0f, 65504.0f)));
        }
    }
    """
}
