import SwiftUI
import AppKit

/// 编辑中的临时状态（Command Line Tools 没有 @State 宏，放在 ObservableObject 里）
final class PreEditState: ObservableObject {
    var dragIdx: Int?
    var dragStartY = 0.0, dragStartV = 0.0, dragDX = 0.0
    var ignoring = false
    var lastUp: (t: Date, fx: Double)?
    @Published var baseline: CGFloat?       // 曲线的显示基线（第一次点下的位置，屏幕 y）
    @Published var xform: PreXform?
    var viewH: CGFloat = 600
}

/// 渲染前拼接校正：在低分辨率草图上调旋转与地平线曲线，确定后继续渲染
struct PreRenderView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var st = PreEditState()

    private let pad: CGFloat = 20

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                if let img = model.preImage, let d = model.draft {
                    let _ = { st.viewH = geo.size.height; model.preViewW = max(800, Int(geo.size.width * (NSScreen.main?.backingScaleFactor ?? 2))) }()
                    let aspect = CGFloat(img.width) / CGFloat(img.height)
                    let availW = max(1, geo.size.width - 2 * pad), availH = max(1, geo.size.height - 2 * pad)
                    let rw = min(availW, availH * aspect), rh = rw / aspect
                    let rect = CGRect(x: (geo.size.width - rw) / 2, y: (geo.size.height - rh) / 2, width: rw, height: rh)
                    ZStack(alignment: .topLeading) {
                        Checkerboard()
                            .frame(width: rw, height: rh)
                            .shadow(color: .black.opacity(0.25), radius: 12, y: 4)   // 与渲染后的预览同样的投影
                            .offset(x: rect.minX, y: rect.minY)
                        Image(decorative: img, scale: 1)
                            .resizable()
                            .frame(width: rw, height: rh)
                            .offset(x: rect.minX, y: rect.minY)
                        Canvas { ctx, _ in drawOverlay(ctx, rect: rect, draft: d) }
                            .allowsHitTesting(false)
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(drag(rect: rect))
                            .allowsHitTesting(!model.preConfirmed)
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .overlay(alignment: .bottom) {
                        if !model.preConfirmed { StraightenDial().padding(.bottom, 14) }
                    }
                    .onAppear { refreshXform() }
                    .onChange(of: model.preAngle) { _, _ in refreshXform() }
                }
            }
            .background(Color(nsColor: .underPageBackgroundColor))   // 画布外的背景与渲染后的预览一致
            Divider()
            controls
        }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            if model.preConfirmed {
                ProgressView().controlSize(.small)
                Text(L10n.t("已确定，正在渲染…", "Confirmed, rendering…")).font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 8)
            } else {
            if !model.preCurve.anchors.isEmpty {
                Button(L10n.t("清除曲线", "Clear Curve")) { model.beginUndo(); model.preCurve = HorizonCurve(); model.rerenderDraft(); model.endUndo() }
                    .buttonStyle(.plain).foregroundStyle(.secondary).font(.callout)
            }
            Spacer(minLength: 8)
            Text(L10n.t("按住画面上下拖动拉地平线曲线，左右拖动移动锚点（可拖到最左 / 最右边缘），双击删除",
                        "Drag up/down to bend the horizon curve, left/right to move an anchor (up to either edge), double-click to remove"))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Button { model.answerAdjust(PreAdjust(angle: model.preAngle, curve: model.preCurve)) } label: {
                HStack(spacing: 4) {
                    CenteredLabel(L10n.t("确定并渲染", "Confirm & Render"), "checkmark")
                    Text("(↩)").opacity(0.7)
                }
            }
            .capsuleButton(prominent: true)
            .fixedSize()
            .help(L10n.t("确定并渲染（回车）", "Confirm & Render (Return)"))
            Button { model.answerAdjust(PreAdjust(angle: 0, curve: HorizonCurve())) } label: { Text(L10n.t("不校正", "Skip")) }
                .buttonStyle(.plain).foregroundStyle(.secondary).font(.callout)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 56)
    }

    private func refreshXform() {
        guard let d = model.draft else { return }
        st.xform = PreXform(source: d.source, angleDeg: model.preAngle, curve: model.preCurve, fullPad: true)
    }

    // 屏幕 ↔ 画布的换算：图像宽 = 画布宽 bounds.w；曲线幅度以 h1（旋转后外接框高）为单位
    private func drawOverlay(_ ctx: GraphicsContext, rect: CGRect, draft: PreDraft) {
        guard let x = st.xform else { return }
        // 渲染后自动裁剪的预估框：框外压暗，框内就是渲染完成后默认显示的画面（否则草图上看到的是带斜边的整块画布，
        // 斜边让倾斜显得更明显，裁成矩形后只剩画面内容本身的斜度，看起来就“没拉那么多”）
        if let c = model.preCrop {
            let cr = CGRect(x: rect.minX + c.minX * rect.width, y: rect.minY + c.minY * rect.height,
                            width: c.width * rect.width, height: c.height * rect.height)
            var outside = Path(rect)
            outside.addRect(cr)
            ctx.fill(outside, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
            ctx.stroke(Path(cr), with: .color(.white.opacity(0.85)), lineWidth: 1)
        }
        // 稀疏网格：与渲染后的旋转 / 地平线校正共用同一套排线规则与线型（RotationGrid）
        var g = Path()
        // 参考框 = 未旋转（0°）时的画布，按当前显示比例换算：格子比例与 0° 时一致，旋转时中间的线不动、两侧增减
        let k0 = rect.width / CGFloat(x.bounds.w)
        let b0 = PreXform(source: draft.source, angleDeg: 0, curve: HorizonCurve(), fullPad: true).bounds
        let ref = CGSize(width: CGFloat(b0.w) * k0, height: CGFloat(b0.h) * k0)
        for (p0, p1) in RotationGrid.lines(in: rect, ref: ref, viewH: st.viewH, unit: 1) { g.move(to: p0); g.addLine(to: p1) }
        var gc = ctx
        gc.addFilter(.shadow(color: Color(RotationGrid.glowColor).opacity(RotationGrid.glowOpacity), radius: 1, x: 0, y: 0))
        gc.stroke(g, with: .color(Color(RotationGrid.lineColor)), lineWidth: RotationGrid.lineWidth)
        // 曲线
        guard let base = st.baseline, !model.preCurve.anchors.isEmpty else { return }
        let k = rect.height / CGFloat(x.bounds.h)                 // 屏幕点 / 画布像素
        let amp = k * CGFloat(x.h1) / CGFloat(AppModel.horizonGain)
        var path = Path()
        let n = 160
        for i in 0...n {
            let fx = Double(i) / Double(n)
            let p = CGPoint(x: rect.minX + rect.width * CGFloat(fx), y: base + CGFloat(model.preCurve.value(fx)) * amp)
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        ctx.stroke(path, with: .color(.yellow), lineWidth: 1.6)
        for a in model.preCurve.anchors {
            let c = CGPoint(x: rect.minX + rect.width * CGFloat(a.x), y: base + CGFloat(a.v) * amp)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(.yellow))
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(.black.opacity(0.6)), lineWidth: 1)
        }
    }

    private func drag(rect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in
                guard let x = st.xform, rect.contains(v.startLocation) else { return }
                let fx0 = Double((v.startLocation.x - rect.minX) / rect.width)
                if st.dragIdx == nil && !st.ignoring {
                    model.beginUndo()
                    // 双击：删除最近的锚点
                    if let u = st.lastUp, Date().timeIntervalSince(u.t) < 0.3, abs(u.fx - fx0) < HorizonCurve.minGap,
                       model.preCurve.removeNearest(to: fx0) {
                        model.rerenderDraft(); refreshXform()
                        st.ignoring = true; return
                    }
                    if model.preCurve.anchors.isEmpty || st.baseline == nil { st.baseline = v.startLocation.y }
                    let g = model.preCurve.grab(at: fx0)
                    st.dragIdx = g.index
                    st.dragStartY = Double(v.startLocation.y)
                    st.dragStartV = model.preCurve.anchors[g.index].v
                    st.dragDX = g.dx
                }
                guard let i = st.dragIdx, i < model.preCurve.anchors.count else { return }
                // 上下：手柄移动量按 horizonGain 折算成画面位移（向下拖 = 内容下移）；左右：锚点沿画布宽度移动
                let kk = Double(rect.height) / Double(x.bounds.h)
                let dyCanvas = (Double(v.location.y) - st.dragStartY) / kk
                let fx = Double((v.location.x - rect.minX) / rect.width) + st.dragDX
                model.preCurve.move(i, x: fx, v: st.dragStartV + AppModel.horizonGain * dyCanvas / x.h1)
                model.rerenderDraft()
            }
            .onEnded { v in
                if !st.ignoring {
                    model.preCurve.pruneZero()
                    model.rerenderDraft()
                    if let x = st.xform, rect.width > 0 { _ = x; st.lastUp = (Date(), Double((v.startLocation.x - rect.minX) / rect.width)) }
                }
                st.dragIdx = nil; st.ignoring = false
                model.endUndo()
                refreshXform()
            }
    }
}
