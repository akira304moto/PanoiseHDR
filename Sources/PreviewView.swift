import SwiftUI
import AppKit

/// 预览 + 裁剪 + 导出
struct PreviewPane: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                if let r = model.result {
                    let _ = { model.previewViewport = geo.size }()   // 过渡动画里按同样的规则算缩放
                    // 缩放 1 = 整张画面恰好放进可视区（横图按页宽、竖图按页高）；更大时滚动查看
                    let pad = CGFloat(AppModel.previewPad)
                    // 旋转校正后画面是旋转内容的外接框
                    let fr = model.displayFrame(r)
                    let s = min(max(1, geo.size.width - 2 * pad) / CGFloat(fr.w),
                                max(1, geo.size.height - 2 * pad) / CGFloat(fr.h))
                    let size = CGSize(width: CGFloat(fr.w) * s, height: CGFloat(fr.h) * s)
                    let canvas = CGSize(width: CGFloat(r.width) * s, height: CGFloat(r.height) * s)
                    ZoomScrollView(zoom: $model.zoom, maxZoom: AppModel.maxZoom,
                                   contentSize: CGSize(width: geo.size.width, height: size.height + 2 * pad),
                                   model: model,
                                   // 画面比可视区窄时（竖图）SwiftUI 把内容水平居中，裁剪框与交互层的原点要一致
                                   imageFrame: CGRect(origin: CGPoint(x: (geo.size.width - size.width) / 2, y: pad), size: size),
                                   imageScale: Double(s)) {
                        AnyView(
                            ZStack {
                                Checkerboard()
                                let hdrOn = model.showHDR && AppModel.screenSupportsHDR && r.previewHDR != nil && model.editSDR == nil
                                EDRImageView(image: hdrOn ? (model.warpedHDR ?? r.previewHDR!) : (model.editSDR ?? model.warpedSDR ?? r.previewSDR), hdr: hdrOn,
                                             canvasSize: canvas, angle: model.angle)
                            }
                            .frame(width: size.width, height: size.height)
                            .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                            .padding(pad)
                            .environmentObject(model)
                        )
                    }
                }
            }
            .background(Color(nsColor: .underPageBackgroundColor))
            .overlay(alignment: .bottom) {
                if model.straighten && model.result != nil {
                    StraightenDial().padding(.bottom, 14)
                }
            }

            Divider()
            CropToolbar()
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(.bar)
        }
        .alert(L10n.t("导出失败", "Export Failed"), isPresented: Binding(get: { model.exportError != nil }, set: { if !$0 { model.exportError = nil } })) {
            Button(L10n.t("好", "OK")) { model.exportError = nil }
        } message: {
            Text(model.exportError ?? "")
        }
    }
}

// MARK: - 可缩放画布

/// NSScrollView 承载预览：触控板捏合缩放、滚动平移；最小缩放为整张画面放进可视区（magnification 1）。
/// 文档视图比可视区小时居中显示。裁剪框的拖动位移在文档坐标中计算，不受缩放影响。
struct ZoomScrollView: NSViewRepresentable {
    @Binding var zoom: Double
    let maxZoom: Double
    let contentSize: CGSize
    let model: AppModel
    let imageFrame: CGRect
    let imageScale: Double
    let content: () -> AnyView

    init(zoom: Binding<Double>, maxZoom: Double, contentSize: CGSize, model: AppModel,
         imageFrame: CGRect, imageScale: Double, @ViewBuilder content: @escaping () -> AnyView) {
        _zoom = zoom; self.maxZoom = maxZoom; self.contentSize = contentSize
        self.model = model; self.imageFrame = imageFrame; self.imageScale = imageScale; self.content = content
    }

    final class Coordinator: NSObject {
        var zoom: Binding<Double>
        /// 上一次已经应用到滚动视图的 zoom。只有 zoom 相对它变化（按钮 / 快捷键 / 重置）才做动画；
        /// 捏合过程中实际倍数变了而 zoom 没变，不能被当成「要回到 zoom」，否则会和手势互相拉扯而抖动
        var appliedZoom: Double = 1
        init(zoom: Binding<Double>) { self.zoom = zoom }
        /// 视野缩放时（含捏合过程中）立即按当前倍数重绘裁剪框，手柄在屏幕上的大小逐帧保持不变；
        /// 不经过 SwiftUI 状态，避免和缩放手势互相拉扯
        @objc func clipBoundsChanged(_ n: Notification) {
            guard let clip = n.object as? NSClipView, let document = clip.documentView as? PreviewDocumentView else { return }
            document.overlay.render()
        }
        /// 捏合结束后把实际倍数写回模型
        @objc func didMagnify(_ n: Notification) {
            guard let sv = n.object as? NSScrollView else { return }
            let z = Double(sv.magnification)
            appliedZoom = z
            if abs(z - zoom.wrappedValue) > 1e-3 { zoom.wrappedValue = z }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(zoom: $zoom) }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView()
        sv.contentView = CenteringClipView()
        sv.drawsBackground = false
        sv.hasHorizontalScroller = true
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.allowsMagnification = true
        sv.minMagnification = 1
        sv.maxMagnification = maxZoom
        let document = PreviewDocumentView(model: model, scale: imageScale, content: content())
        document.frame = CGRect(origin: .zero, size: contentSize)
        document.imageFrame = imageFrame
        document.layoutCanvas()
        sv.documentView = document
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.didMagnify(_:)),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: sv)
        sv.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.clipBoundsChanged(_:)),
                                               name: NSView.boundsDidChangeNotification, object: sv.contentView)
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        context.coordinator.zoom = $zoom
        guard let document = sv.documentView as? PreviewDocumentView else { return }
        document.host.rootView = content()
        if document.frame.size != contentSize { document.setFrameSize(contentSize) }
        document.imageFrame = imageFrame
        document.layoutCanvas()
        document.interaction.scale = imageScale
        document.overlay.update(crop: model.crop, scale: imageScale, dragging: model.dragging,
                                grid: model.angleDragging || model.horizonEditing, sides: model.dragSides, result: model.result)
        document.window?.invalidateCursorRects(for: document)
        document.window?.invalidateCursorRects(for: document.interaction)
        sv.maxMagnification = maxZoom
        let z = min(max(zoom, 1), maxZoom)
        if z != zoom { DispatchQueue.main.async { zoom = z } }
        // 按钮 / 快捷键改变的缩放：以可视区中心为基准平滑过渡。
        // 只在 zoom 本身变化时触发；视野正在捏合或动画中时，实际倍数与 zoom 暂时不同是正常的
        if abs(z - context.coordinator.appliedZoom) > 1e-3 {
            context.coordinator.appliedZoom = z
            let b = sv.contentView.bounds
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                sv.animator().setMagnification(z, centeredAt: CGPoint(x: b.midX, y: b.midY))
            }
        }
    }

    static func dismantleNSView(_ sv: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }
}

/// 文档比可视区小时居中
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView else { return r }
        if r.width > doc.frame.width { r.origin.x = (doc.frame.width - r.width) / 2 }
        if r.height > doc.frame.height { r.origin.y = (doc.frame.height - r.height) / 2 }
        return r
    }
}

/// 底栏里系统玻璃按钮的实际高度（随系统版本 / 控件尺寸而定）：分段与缩放控件按它取高，才能与按钮上下对齐
struct BarHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

extension View {
    /// 上报这个控件的实际高度；底栏取所有上报值中最大的（导出按钮最高），其余控件都按它对齐
    func reportBarHeight() -> some View {
        background(GeometryReader { g in Color.clear.preference(key: BarHeightKey.self, value: g.size.height) })
    }
}

/// 玻璃按钮的实际宽度：二选一分段里每一段取同样的宽度
struct BarWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

final class BarMetrics: ObservableObject {
    @Published var height: CGFloat = barButtonHeight
    @Published var buttonWidth: CGFloat = 100
}

struct CropToolbar: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var bar = BarMetrics()

    var body: some View {
        HStack(spacing: 14) {
            GlassSegmented(selection: $model.cropMode, options: CropMode.allCases.map { ($0, $0.displayName) },
                           height: bar.height, font: .body)
            .frame(width: 2 * bar.buttonWidth + 6)   // 每段与右边的按钮同宽（6 = 轨道两侧各 3 的内边距）
            .help(L10n.t(
                "边界自适应：边界始终贴合不透明区域、不含透明（默认）；拖动边时其余边自动取最优\n手动：拖动裁剪框的边和角，不受限制",
                "Auto Fit: keeps the crop inside opaque pixels with no transparency (default); dragging one edge optimizes the others\nManual: drag edges and corners freely"
            ))

            // 地平线校正：点按钮进入 / 再点退出；曲线每次松手就自动应用，没有「确定 / 取消」
            Button { model.horizonEditing ? model.endHorizonEdit() : model.beginHorizonEdit() } label: {
                CenteredLabel(L10n.t("地平线校正", "Horizon"), "waveform.path")
            }
            .capsuleButton(prominent: model.horizonEditing || !model.appliedHorizon.isIdentity)
            .disabled(model.result == nil)
            .fixedSize()
            .reportBarHeight()
            .help(L10n.t(
                "地平线校正：点一下进入，在低分辨率预览上按住并上下拖动（此时裁剪框关闭，整幅画面都可拉；两端的锚点可拖到最左 / 最右边缘），拉一条很轻微的曲线，修正以那一点为中心的地平线弯曲；拖动幅度只有实际位移的 1/4；双击锚点删除；松手即应用，再点一下退出",
                "Horizon correction: click to enter, drag up/down on the preview to gently bend the horizon curve (1/4 sensitivity; anchors can reach either edge), double-click an anchor to remove, release to apply, click again to exit"
            ))
            if model.horizonEditing && !model.horizon.anchors.isEmpty {
                Button { model.clearHorizon() } label: { Text(L10n.t("清除曲线", "Clear Curve")) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .font(.callout)
                    .fixedSize()
            }

            Button { model.straighten.toggle() } label: {
                CenteredLabel(L10n.t("旋转校正", "Straighten"), "level")
            }
            .capsuleButton(prominent: model.straighten)
            .disabled(model.result == nil)
            .fixedSize()
            .reportBarHeight()
            .background(GeometryReader { g in Color.clear.preference(key: BarWidthKey.self, value: g.size.width) })
            .help(L10n.t(
                "旋转校正：拖动手柄把画布在 ±3° 内微调水平，裁剪边界随之实时更新；双击刻度尺回中",
                "Straighten: drag the dial within ±3° to level the panorama while updating the crop; double-click the ruler to reset"
            ))

            if model.result != nil && (model.straighten || model.angle != 0) {
                Text(model.angle == 0 ? "0.00°" : String(format: "%+.2f°", -model.angle))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(model.angle == 0 ? Color.secondary : Color.primary)
                    .fixedSize()
            }

            Spacer(minLength: 8)

            if let r = model.result {
                HStack(spacing: 8) {
                    if model.cropTransparent {
                        Label(model.format == .heic ? L10n.t("含透明区域", "Has Transparency") : L10n.t("透明处为黑色", "Black Borders"), systemImage: "checkerboard.rectangle")
                            .foregroundStyle(.orange)
                            .transition(.identity)   // 出现 / 消失不要动画（切换裁剪模式的动画会让它飞入）
                            .help(model.format == .heic ? L10n.t("导出的 HEIC 将带透明通道", "Exported HEIC will include an alpha channel") : L10n.t("JPEG 不支持透明，透明区域将导出为黑色", "JPEG does not support transparency; transparent areas will be black"))
                    }
                    Text(String(format: "%d × %d", model.crop.w, model.crop.h))
                        .monospacedDigit()
                }
                .font(.callout)
                .lineLimit(1)
                .fixedSize()
                .transaction { $0.animation = nil }

                if r.hasHDR && AppModel.screenSupportsHDR {
                    Button { model.showHDR.toggle() } label: { HDRBadge(on: model.showHDR) }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help(model.showHDR ? L10n.t("正以 HDR 显示预览，点击切换为 SDR", "Previewing in HDR; click to switch to SDR") : L10n.t("点击以 HDR 显示预览", "Click to preview in HDR"))
                } else if r.hasHDR {
                    HDRBadge()
                        .help(L10n.t("导出文件包含 HDR；当前屏幕不支持 HDR 显示，预览为 SDR", "Export preserves HDR; current display does not support HDR preview"))
                }
            }

            ZoomControl(height: bar.height)

            // 导出中同一位置变为“停止导出”（Esc 亦可）
            if model.exporting {
                ProgressView().controlSize(.small)
                Button { model.cancelExport() } label: { CenteredLabel(L10n.t("停止导出", "Stop Export"), "stop.fill") }
                    .capsuleButton()
                    .help(L10n.t("停止导出（Esc）", "Stop Export (Esc)"))
                    .fixedSize()
                    .reportBarHeight()
            } else {
                Button { model.export() } label: {
                    HStack(spacing: 4) { CenteredLabel(L10n.t("导出", "Export"), "square.and.arrow.up"); Text("(↩)").opacity(0.7) }
                }
                    .capsuleButton(prominent: true)
                    .help(L10n.t("导出（回车 / ⌘E）", "Export (Return / ⌘E)"))
                    .keyboardShortcut("e", modifiers: .command)
                    .fixedSize()
                    .reportBarHeight()
            }
        }
        .controlSize(.regular)
        // 底栏始终一行；窗口最小宽度保证放得下（见 PanoiseHDRApp）
        .lineLimit(1)
        .frame(height: bar.height)
        .onPreferenceChange(BarHeightKey.self) { h in
            if h > 0, abs(h - bar.height) > 0.5 { bar.height = h }
        }
        .onPreferenceChange(BarWidthKey.self) { w in
            if w > 0, abs(w - bar.buttonWidth) > 0.5 { bar.buttonWidth = w }
        }
    }
}

// MARK: - 透明棋盘格

struct Checkerboard: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Canvas { ctx, size in
            let c: CGFloat = 10
            let a = scheme == .dark ? Color(white: 0.22) : Color(white: 0.96)
            let b = scheme == .dark ? Color(white: 0.30) : Color(white: 0.86)
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(a))
            var p = Path()
            var y: CGFloat = 0, row = 0
            while y < size.height {
                var x: CGFloat = row % 2 == 0 ? 0 : c
                while x < size.width { p.addRect(CGRect(x: x, y: y, width: c, height: c)); x += 2 * c }
                y += c; row += 1
            }
            ctx.fill(p, with: .color(b))
        }
    }
}

// MARK: - EDR 图像视图（CALayer 支持扩展动态范围）

/// 显示预览图。图像放在容器的子图层里：容器铺满旋转后的外接框，子图层取未旋转画布的大小、绕中心旋转。
struct EDRImageView: NSViewRepresentable {
    let image: CGImage
    let hdr: Bool
    var canvasSize: CGSize = .zero      // 未旋转画布的显示尺寸（.zero = 铺满容器）
    var angle: Double = 0               // 旋转校正角（度，顺时针为正）

    final class Container: NSView {
        let imageLayer = CALayer()
        var canvasSize = CGSize.zero { didSet { if canvasSize != oldValue { needsLayout = true } } }
        var angle = 0.0 { didSet { if angle != oldValue { needsLayout = true } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            imageLayer.contentsGravity = .resize
            imageLayer.minificationFilter = .trilinear
            imageLayer.magnificationFilter = .linear
            layer?.addSublayer(imageLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layout() {
            super.layout()
            arrange()
        }

        /// 子图层居中、绕中心旋转；关闭隐式动画，使拖动手柄时画面立即跟手
        func arrange() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let size = canvasSize == .zero ? bounds.size : canvasSize
            imageLayer.bounds = CGRect(origin: .zero, size: size)
            imageLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            // 图层坐标 y 向上，正角为逆时针；校正角以顺时针为正，取负
            imageLayer.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(-angle * Double.pi / 180)))
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> Container {
        Container(frame: .zero)
    }

    func updateNSView(_ v: Container, context: Context) {
        v.layer?.wantsExtendedDynamicRangeContent = hdr
        v.imageLayer.wantsExtendedDynamicRangeContent = hdr
        if (v.imageLayer.contents as! CGImage?) !== image {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            v.imageLayer.contents = image
            CATransaction.commit()
        }
        v.canvasSize = canvasSize
        v.angle = angle
        v.arrange()
    }
}

// MARK: - 裁剪手柄的尺寸

/// 旋转 / 地平线校正时的稀疏参考网格：渲染后（裁剪框内）与渲染前（草图）共用同一套分格规则与线型
enum RotationGrid {
    /// 参考网格。格子比例与以前一样：参考框横纵各等分成 N 份（N 由窗口高度决定，线距不小于 60 点）。
    /// 但线从当前框的中心按这个固定线距向两侧排：旋转时框变大变小，中间的线不动，只在两侧增减，不会整体跳。
    /// - ref: 参考框尺寸（绘制点）：渲染前为未旋转的画布，渲染后为网格出现时的裁剪框；为空时用当前框（= 旧的等分）
    /// - viewH: 预览区（窗口）高度；unit: 1 个屏幕点 = unit 个绘制点
    static func lines(in r: CGRect, ref: CGSize? = nil, viewH: CGFloat, unit: CGFloat) -> [(CGPoint, CGPoint)] {
        let R = ref ?? r.size
        guard R.width > 0, R.height > 0 else { return [] }
        let nWin = min(8, max(3, Int((viewH / 110).rounded())))
        let nx = min(nWin, max(2, Int(R.width / unit / 60)))
        let ny = min(nWin, max(2, Int(R.height / unit / 60)))
        let sx = R.width / CGFloat(nx), sy = R.height / CGFloat(ny)
        let margin = 2 * unit                                   // 贴着框边的线不画
        // 份数为偶数时中心有一条线，奇数时中心落在格子中间：与参考框等分的位置一致
        func positions(_ c: CGFloat, _ half: CGFloat, _ s: CGFloat, _ n: Int) -> [CGFloat] {
            let phase: CGFloat = n % 2 == 0 ? 0 : 0.5
            var out: [CGFloat] = []
            let m = Int(ceil(half / s)) + 1
            for j in -m...m {
                let d = (CGFloat(j) + phase) * s
                if abs(d) < half - margin { out.append(c + d) }
            }
            return out
        }
        var out: [(CGPoint, CGPoint)] = []
        for x in positions(r.midX, r.width / 2, sx, nx) { out.append((CGPoint(x: x, y: r.minY), CGPoint(x: x, y: r.maxY))) }
        for y in positions(r.midY, r.height / 2, sy, ny) { out.append((CGPoint(x: r.minX, y: y), CGPoint(x: r.maxX, y: y))) }
        return out
    }
    static let lineWidth: CGFloat = 0.75      // 屏幕点（= HandleMetrics.thirdsLine / unit）
    static let lineColor = NSColor.black.withAlphaComponent(0.6)
    static let glowColor = NSColor.white
    static let glowOpacity: CGFloat = 0.35
}

/// 手柄在文档坐标里的尺寸。以屏幕点为基准，除以放大倍数，放大预览时手柄在屏幕上不会跟着变大；
/// 裁剪框在屏幕上很窄时（超长照片）再按框的短边缩小手柄，并限制四角的响应范围，避免盖住整条边。
struct HandleMetrics {
    let rect: CGRect          // 裁剪框（文档坐标）
    let unit: CGFloat         // 1 个屏幕点 = unit 个文档点
    let visual: CGFloat       // 外观缩放：0.4…1
    let hit: CGFloat          // 响应范围缩放：0.7…1（缩得比外观少，保证抓得住）

    init(rect: CGRect, magnification: Double) {
        let m = CGFloat(max(magnification, 0.05))
        self.rect = rect
        unit = 1 / m
        let shortScreen = min(rect.width, rect.height) * m
        visual = min(1, max(0.4, shortScreen / 90))
        hit = min(1, max(0.7, shortScreen / 60))
    }

    var outline: CGFloat { 1.5 * unit }                    // 框线宽
    var thirdsLine: CGFloat { 0.75 * unit }                // 三分线宽
    var shadow: CGFloat { unit }                           // 阴影半径
    var arm: CGFloat { 16 * visual * unit }                // 角标每臂长
    var cornerStroke: CGFloat { 4 * visual * unit }        // 角标线宽
    var capsuleLong: CGFloat { 26 * visual * unit }        // 边中点胶囊长
    var capsuleThick: CGFloat { 5 * visual * unit }        // 边中点胶囊粗
    /// 角的响应范围半边长：不超过短边的 30%，否则窄框的左右边会被两端的角占满
    var cornerHit: CGFloat { min(22 * hit * unit, min(rect.width, rect.height) * 0.3) }
    var edgeHit: CGFloat { 7 * hit * unit }                // 边的响应范围半宽

    func edgeRect(_ h: CropHandle) -> CGRect {
        let r = rect, c = cornerHit, e = edgeHit
        switch h {
        case .left: return CGRect(x: r.minX - e, y: r.minY + c, width: 2 * e, height: max(r.height - 2 * c, 1))
        case .right: return CGRect(x: r.maxX - e, y: r.minY + c, width: 2 * e, height: max(r.height - 2 * c, 1))
        case .top: return CGRect(x: r.minX + c, y: r.minY - e, width: max(r.width - 2 * c, 1), height: 2 * e)
        default: return CGRect(x: r.minX + c, y: r.maxY - e, width: max(r.width - 2 * c, 1), height: 2 * e)
        }
    }

    func cornerRect(_ p: CGPoint) -> CGRect {
        CGRect(x: p.x - cornerHit, y: p.y - cornerHit, width: 2 * cornerHit, height: 2 * cornerHit)
    }
}

// MARK: - 裁剪框

/// 裁剪框的绘制：遮罩、框线、三分线与手柄都是 CAShapeLayer 矢量图层，任何放大倍数下线宽都精确清晰
/// （不依赖 SwiftUI 的光栅化，放大到 300% 以上也不会变细）。
/// 框的四条边由同一组插值驱动、逐帧一起重绘，所以遮罩与手柄始终同步：
/// 正在被拖的边立即跟手，其余边（自由求解、旋转、切换模式时的大幅跳变）平滑过渡到目标。
final class CropOverlayView: NSView {
    let model: AppModel
    private var scale = 1.0
    private var dragging = false
    private var shown = [Double](repeating: 0, count: 4)     // 当前显示的 x0, y0, x1, y1（画布像素）
    private var target = [Double](repeating: 0, count: 4)
    private var ready = false
    private weak var lastResult: StitchResult?
    private var timer: Timer?
    private var lastTick = 0.0

    private var showGrid = false
    /// 参考网格的参考框（图像像素）：网格出现时的框，旋转过程中格子大小不变（见 RotationGrid.lines）
    private var gridRef: (hz: Bool, size: CGSize)?
    private let dimLayer = CAShapeLayer()
    private let gridLayer = CAShapeLayer()
    private let thirdsLayer = CAShapeLayer()
    private let outlineLayer = CAShapeLayer()
    private let cornerLayer = CAShapeLayer()
    private let capsuleLayer = CAShapeLayer()
    private let curveLayer = CAShapeLayer()      // 地平线校正曲线
    private let dotLayer = CAShapeLayer()        // 曲线上的锚点

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        let white = NSColor.white.cgColor
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.5).cgColor
        gridLayer.strokeColor = RotationGrid.lineColor.cgColor
        gridLayer.fillColor = nil
        gridLayer.shadowColor = RotationGrid.glowColor.cgColor      // 深色线外加一圈浅色晕，深浅画面上都看得清
        gridLayer.shadowOffset = .zero
        gridLayer.shadowOpacity = Float(RotationGrid.glowOpacity)
        thirdsLayer.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
        thirdsLayer.fillColor = nil
        outlineLayer.strokeColor = white
        outlineLayer.fillColor = nil
        cornerLayer.strokeColor = white
        cornerLayer.fillColor = nil
        cornerLayer.lineCap = .round
        cornerLayer.lineJoin = .round
        capsuleLayer.fillColor = white
        capsuleLayer.strokeColor = nil
        for l in [outlineLayer, cornerLayer, capsuleLayer] {
            l.shadowColor = NSColor.black.cgColor
            l.shadowOffset = .zero
            l.shadowOpacity = l === outlineLayer ? 0.5 : 0.45
        }
        curveLayer.strokeColor = NSColor.systemYellow.cgColor
        curveLayer.fillColor = nil
        curveLayer.lineCap = .round
        curveLayer.lineJoin = .round
        curveLayer.shadowColor = NSColor.black.cgColor
        curveLayer.shadowOffset = .zero
        curveLayer.shadowOpacity = 0.6
        dotLayer.fillColor = NSColor.systemYellow.cgColor
        dotLayer.strokeColor = white
        dotLayer.shadowColor = NSColor.black.cgColor
        dotLayer.shadowOffset = .zero
        dotLayer.shadowOpacity = 0.6
        for l in [dimLayer, gridLayer, thirdsLayer, outlineLayer, cornerLayer, capsuleLayer, curveLayer, dotLayer] { layer?.addSublayer(l) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { timer?.invalidate() }

    /// 只负责显示，鼠标事件交给下面的交互视图与文档
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// sides：正在被拖的边（左、右、上、下）——这些边立即跟手，其余边向目标平滑过渡
    func update(crop c: IRect, scale: Double, dragging: Bool, grid: Bool,
                sides: (l: Bool, r: Bool, t: Bool, b: Bool), result: StitchResult?) {
        self.scale = scale
        self.dragging = dragging
        if grid && !showGrid { gridRef = nil }   // 网格重新出现：参考框取这时的裁剪框
        self.showGrid = grid
        target = [Double(c.x0), Double(c.y0), Double(c.x1), Double(c.y1)]
        if !ready || lastResult !== result { shown = target; ready = true; lastResult = result }
        let snap = [sides.l, sides.t, sides.r, sides.b]
        for i in 0..<4 where snap[i] { shown[i] = target[i] }
        if settled {
            shown = target
            stopTimer()
        } else {
            startTimer()
        }
        render()
    }

    private var settled: Bool {
        for i in 0..<4 where abs(shown[i] - target[i]) * scale > 0.3 { return false }
        return true
    }

    private func startTimer() {
        guard timer == nil else { return }
        lastTick = CACurrentMediaTime()
        let t = Timer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTick, 1.0 / 240), 0.05)
        lastTick = now
        let k = 1 - exp(-dt / 0.055)
        for i in 0..<4 { shown[i] += (target[i] - shown[i]) * k }
        if settled { shown = target; stopTimer() }
        render()
    }

    /// 按当前显示的框与滚动视图的实时放大倍数重画所有图层（无隐式动画）
    func render() {
        guard ready, bounds.width > 0, bounds.height > 0 else { return }
        let W = bounds.width, H = bounds.height
        let s = scale
        // 以左上角为原点的视图坐标；图层坐标 y 向上，用 flip 转换
        // 地平线校正时裁剪框关闭：参考网格与曲线铺满整幅画面（含裁剪框外），框与手柄都不画
        var box = [shown[0], shown[1], shown[2], shown[3]]
        let hz = model.horizonEditing
        if hz, let res = model.result { let f = res.frameSize(angle: model.angle); box = [0, 0, Double(f.w), Double(f.h)] }
        let r = CGRect(x: box[0] * s, y: box[1] * s,
                       width: max((box[2] - box[0]) * s, 0), height: max((box[3] - box[1]) * s, 0))
        let m = HandleMetrics(rect: r, magnification: Double(enclosingScrollView?.magnification ?? 1))
        func flip(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: H - p.y) }
        func flipRect(_ q: CGRect) -> CGRect { CGRect(x: q.minX, y: H - q.maxY, width: q.width, height: q.height) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [dimLayer, gridLayer, thirdsLayer, outlineLayer, cornerLayer, capsuleLayer, curveLayer, dotLayer] { l.frame = CGRect(x: 0, y: 0, width: W, height: H) }

        let dim = CGMutablePath()
        dim.addRect(CGRect(x: 0, y: 0, width: W, height: H))
        dim.addRect(flipRect(r))
        dimLayer.path = hz ? nil : dim

        // 旋转时的水平 / 垂直参考网格：只画在裁剪框内。格子 = 网格出现时的框横纵各等分 N 份（与框同比例），
        // 之后从框中心按这个线距向两侧排：拖动手柄时裁剪框变化，中间的线不动，只在两侧增减（见 RotationGrid.lines）。
        // 不随画布旋转，用来对照地平线与竖直线
        if showGrid, r.width > 1, r.height > 1 {
            let gp = CGMutablePath()
            let viewH = enclosingScrollView?.frame.height ?? bounds.height
            let boxSize = CGSize(width: box[2] - box[0], height: box[3] - box[1])
            if gridRef == nil || gridRef!.hz != hz { gridRef = (hz, boxSize) }   // 地平线校正（铺满整幅）与裁剪框各用各的参考框
            let ref = CGSize(width: gridRef!.size.width * s, height: gridRef!.size.height * s)
            for (p0, p1) in RotationGrid.lines(in: r, ref: ref, viewH: viewH, unit: m.unit) {
                gp.move(to: flip(p0)); gp.addLine(to: flip(p1))
            }
            gridLayer.path = gp
            gridLayer.lineWidth = m.thirdsLine
            gridLayer.shadowRadius = m.unit
        } else {
            gridLayer.path = nil
        }

        if dragging && !hz {
            let g = CGMutablePath()
            for k in 1...2 {
                let x = r.minX + r.width * CGFloat(k) / 3, y = r.minY + r.height * CGFloat(k) / 3
                g.move(to: flip(CGPoint(x: x, y: r.minY))); g.addLine(to: flip(CGPoint(x: x, y: r.maxY)))
                g.move(to: flip(CGPoint(x: r.minX, y: y))); g.addLine(to: flip(CGPoint(x: r.maxX, y: y)))
            }
            thirdsLayer.path = g
            thirdsLayer.lineWidth = m.thirdsLine
        } else {
            thirdsLayer.path = nil
        }

        outlineLayer.path = hz ? nil : CGPath(rect: flipRect(r), transform: nil)
        outlineLayer.lineWidth = m.outline
        outlineLayer.shadowRadius = m.shadow

        // 角：两臂朝框内
        let L = m.arm
        let corners: [(CGPoint, CGFloat, CGFloat)] = [
            (CGPoint(x: r.minX, y: r.minY), 1, 1), (CGPoint(x: r.maxX, y: r.minY), -1, 1),
            (CGPoint(x: r.minX, y: r.maxY), 1, -1), (CGPoint(x: r.maxX, y: r.maxY), -1, -1),
        ]
        let cp = CGMutablePath()
        for (p, sx, sy) in corners {
            cp.move(to: flip(CGPoint(x: p.x + sx * L, y: p.y)))
            cp.addLine(to: flip(p))
            cp.addLine(to: flip(CGPoint(x: p.x, y: p.y + sy * L)))
        }
        cornerLayer.path = hz ? nil : cp
        cornerLayer.lineWidth = m.cornerStroke
        cornerLayer.shadowRadius = 1.5 * m.unit

        // 边中点的胶囊：不超过这条边可抓取长度的一半
        let capsules = CGMutablePath()
        for h in [CropHandle.left, .right, .top, .bottom] {
            let e = m.edgeRect(h)
            let vertical = h == .left || h == .right
            let along = max(vertical ? e.height : e.width, 1)
            let long = min(m.capsuleLong, along * 0.5)
            let size = vertical ? CGSize(width: m.capsuleThick, height: long) : CGSize(width: long, height: m.capsuleThick)
            let cr = CGRect(x: e.midX - size.width / 2, y: e.midY - size.height / 2, width: size.width, height: size.height)
            let rad = min(size.width, size.height) / 2
            capsules.addPath(CGPath(roundedRect: flipRect(cr), cornerWidth: rad, cornerHeight: rad, transform: nil))
        }
        capsuleLayer.path = hz ? nil : capsules
        capsuleLayer.shadowRadius = 1.5 * m.unit

        // 地平线校正曲线：画在第一次点下的基线上，偏移量按 1 / horizonGain 放大（手柄跟手，画面只移 1/4）
        curveLayer.path = nil
        dotLayer.path = nil
        if model.horizonEditing, let res = model.result, !model.horizon.anchors.isEmpty {
            let mag = max(Double(enclosingScrollView?.magnification ?? 1), 0.1)
            let hzc = model.horizon, base = model.horizonBaseline
            let amp = Double(res.height) / AppModel.horizonGain
            let steps = 160
            let path = CGMutablePath()
            var first = true
            for i in 0...steps {
                let fx = box[0] + (box[2] - box[0]) * Double(i) / Double(steps)
                guard let xf = model.canvasFraction(frameX: fx, frameY: base) else { continue }
                let p = flip(CGPoint(x: fx * s, y: (base + hzc.value(xf) * amp) * s))
                if first { path.move(to: p); first = false } else { path.addLine(to: p) }
            }
            curveLayer.path = path
            curveLayer.lineWidth = 2 / mag
            curveLayer.shadowRadius = 2 / mag
            let dots = CGMutablePath()
            let rad = 5 / mag
            for a in hzc.anchors {
                let fx = model.frameX(canvasFraction: a.x, frameY: base)
                guard fx >= box[0] - 1, fx <= box[2] + 1 else { continue }
                let c = flip(CGPoint(x: fx * s, y: (base + a.v * amp) * s))
                dots.addEllipse(in: CGRect(x: c.x - rad, y: c.y - rad, width: 2 * rad, height: 2 * rad))
            }
            dotLayer.path = dots
            dotLayer.lineWidth = 1.5 / mag
            dotLayer.shadowRadius = 2 / mag
        }
        CATransaction.commit()
    }
}

/// 预览文档：边/角手柄调整裁剪框；其余位置（含框内部）拖动只平移（缩放后的）视野。
final class PreviewDocumentView: NSView {
    let host: NSHostingView<AnyView>
    let overlay: CropOverlayView
    let interaction: CropInteractionView
    var imageFrame = CGRect.zero
    private var lastPoint = CGPoint.zero
    private var horizonActive = false          // 本次按下是否在拉地平线曲线
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(model: AppModel, scale: Double, content: AnyView) {
        host = NSHostingView(rootView: content)
        overlay = CropOverlayView(model: model)
        interaction = CropInteractionView(model: model, scale: scale)
        super.init(frame: .zero)
        addSubview(host)
        addSubview(overlay)
        addSubview(interaction)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func layoutCanvas() {
        host.frame = bounds
        overlay.frame = imageFrame
        interaction.frame = imageFrame
        overlay.render()
    }

    override func layout() {
        super.layout()
        layoutCanvas()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return interaction.hitTest(local) ?? self
    }

    private var canPan: Bool { (enclosingScrollView?.magnification ?? 1) > 1.001 }

    override func resetCursorRects() {
        if canPan { addCursorRect(visibleRect, cursor: .openHand) }
    }

    /// 文档坐标 → 输出画面像素
    private func frameCoords(_ p: CGPoint) -> (x: Double, y: Double) {
        let s = max(interaction.scale, 1e-9)
        return (Double(p.x - imageFrame.minX) / s, Double(p.y - imageFrame.minY) / s)
    }

    /// 地平线校正打开时，整幅画面上的拖动都用来拉曲线（裁剪框已关闭），而不是平移视野
    private func inHorizonZone(_ p: CGPoint) -> Bool {
        let m = overlay.model
        guard m.horizonEditing, m.result != nil, interaction.scale > 0 else { return false }
        guard let res = m.result else { return false }
        let f = frameCoords(p), fs = res.frameSize(angle: m.angle)
        return f.x >= 0 && f.x <= Double(fs.w) && f.y >= 0 && f.y <= Double(fs.h)   // 整幅画面都可拉；裁剪框此时已关闭
    }

    override func mouseDown(with event: NSEvent) {
        lastPoint = convert(event.locationInWindow, from: nil)
        horizonActive = inHorizonZone(lastPoint)
        if horizonActive {
            let f = frameCoords(lastPoint)
            if event.clickCount == 2 {
                overlay.model.horizonRemove(frameX: f.x, frameY: f.y)
                horizonActive = false
            } else {
                overlay.model.horizonDown(frameX: f.x, frameY: f.y)
            }
            return
        }
        if canPan { NSCursor.closedHand.set() }
    }

    override func mouseDragged(with event: NSEvent) {
        if horizonActive {
            let f = frameCoords(convert(event.locationInWindow, from: nil))
            overlay.model.horizonDragged(frameX: f.x, frameY: f.y)
            return
        }
        guard canPan, let clip = enclosingScrollView?.contentView else { return }
        // 文档坐标随滚动变化，所以每次用当前坐标与上次坐标的差值平移
        let p = convert(event.locationInWindow, from: nil)
        var o = clip.bounds.origin
        o.x -= p.x - lastPoint.x
        o.y -= p.y - lastPoint.y
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: o, size: clip.bounds.size)).origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
        lastPoint = convert(event.locationInWindow, from: nil)
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        if horizonActive {
            overlay.model.horizonReleased()
            horizonActive = false
            return
        }
        if canPan { NSCursor.openHand.set() }
    }
}

/// 只处理边、角手柄（框内部不再移动裁剪框，交给文档平移视野）。
/// NSView.convert 将屏幕位移变为未放大的文档位移，边和角共用这条事件路径。
final class CropInteractionView: NSView {
    let model: AppModel
    var scale: Double
    private var activeHandle: CropHandle?
    private var startPoint = CGPoint.zero
    private var dragScale = 1.0
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(model: AppModel, scale: Double) {
        self.model = model
        self.scale = scale
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var regions: [(CropHandle, CGRect)] {
        let c = model.crop
        let r = CGRect(x: Double(c.x0) * scale, y: Double(c.y0) * scale,
                       width: Double(c.w) * scale, height: Double(c.h) * scale)
        // 与 CropOverlay 用同一套尺寸；放大倍数取滚动视图的实时值
        let m = HandleMetrics(rect: r, magnification: Double(enclosingScrollView?.magnification ?? 1))
        // 角优先于边。
        return [
            (.topLeft, m.cornerRect(CGPoint(x: r.minX, y: r.minY))), (.topRight, m.cornerRect(CGPoint(x: r.maxX, y: r.minY))),
            (.bottomLeft, m.cornerRect(CGPoint(x: r.minX, y: r.maxY))), (.bottomRight, m.cornerRect(CGPoint(x: r.maxX, y: r.maxY))),
            (.left, m.edgeRect(.left)), (.right, m.edgeRect(.right)),
            (.top, m.edgeRect(.top)), (.bottom, m.edgeRect(.bottom)),
        ]
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if model.horizonEditing { return nil }   // 地平线校正时裁剪框关闭，避免误触
        let local = convert(point, from: superview)
        return regions.contains { $0.1.contains(local) } ? self : nil
    }

    private func cursor(for handle: CropHandle) -> NSCursor {
        switch handle {
        case .move: return .openHand
        case .left: return .frameResize(position: .left, directions: .all)
        case .right: return .frameResize(position: .right, directions: .all)
        case .top: return .frameResize(position: .top, directions: .all)
        case .bottom: return .frameResize(position: .bottom, directions: .all)
        case .topLeft: return .frameResize(position: .topLeft, directions: .all)
        case .topRight: return .frameResize(position: .topRight, directions: .all)
        case .bottomLeft: return .frameResize(position: .bottomLeft, directions: .all)
        case .bottomRight: return .frameResize(position: .bottomRight, directions: .all)
        }
    }

    override func resetCursorRects() {
        // AppKit 对重叠区域最后添加的光标优先，顺序与命中优先级相反。
        for (handle, rect) in regions.reversed() {
            addCursorRect(rect, cursor: cursor(for: handle))
        }
    }

    override func mouseDown(with event: NSEvent) {
        startPoint = convert(event.locationInWindow, from: nil)
        activeHandle = regions.first { $0.1.contains(startPoint) }?.0
        dragScale = scale
        // 边界自适应下双击一条边（或角）：向那个方向求解
        if event.clickCount == 2, let handle = activeHandle, model.cropMode == .auto {
            model.snapToBoundary(handle)
            activeHandle = nil
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let handle = activeHandle, dragScale > 0 else { return }
        autoscroll(with: event)
        let point = convert(event.locationInWindow, from: nil)
        if window != nil { cursor(for: handle).set() }
        model.dragCrop(handle, dx: (point.x - startPoint.x) / dragScale,
                       dy: (point.y - startPoint.y) / dragScale)
    }

    override func mouseUp(with event: NSEvent) {
        if activeHandle != nil { model.endDrag() }
        activeHandle = nil
    }
}

/// 缩放控件：三段固定宽度，“页宽”与百分比切换时整体尺寸不变，不会挤动底栏其他控件
struct ZoomControl: View {
    @EnvironmentObject var model: AppModel
    var height: CGFloat = barButtonHeight

    private var zoomLabel: String { model.zoom <= 1.001 ? L10n.t("页宽", "Fit") : String(format: "%d%%", Int((model.zoom * 100).rounded())) }

    /// 一整条玻璃胶囊（单一形状，没有拼接）：缩小 / 比例 / 放大三段透明按钮叠在上面，
    /// 文字用主色，按下时该段有半透明高亮（裁在胶囊内），整条玻璃自带系统的交互反馈。
    var body: some View {
        HStack(spacing: 0) {
            Button { model.zoom = max(1, model.zoom / 1.5) } label: {
                Image(systemName: "minus.magnifyingglass").frame(width: 36, height: height)
            }
            .keyboardShortcut("-", modifiers: .command)
            .help(L10n.t("缩小（⌘-）", "Zoom Out (⌘-)"))
            .disabled(model.zoom <= 1.001)

            Button { model.zoom = 1 } label: {
                Text(zoomLabel).monospacedDigit().lineLimit(1).frame(width: 46, height: height)
            }
            .keyboardShortcut("0", modifiers: .command)
            .help(L10n.t("缩放到页宽（⌘0）；也可在触控板上捏合缩放", "Zoom to Fit (⌘0); pinch on trackpad also zooms"))

            Button { model.zoom = min(AppModel.maxZoom, model.zoom * 1.5) } label: {
                Image(systemName: "plus.magnifyingglass").frame(width: 36, height: height)
            }
            .keyboardShortcut("=", modifiers: .command)
            .help(L10n.t("放大（⌘=）", "Zoom In (⌘=)"))
            .disabled(model.zoom >= AppModel.maxZoom - 0.001)
        }
        .buttonStyle(ZoomSegmentStyle())
        .clipShape(Capsule())
        .zoomGlass()
        .fixedSize()
    }
}

private struct ZoomSegmentStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .opacity(enabled ? 1 : 0.32)            // 无效时的灰度（原来被主色盖掉了）
            .background(Color.primary.opacity(configuration.isPressed ? 0.14 : 0))
            .contentShape(Rectangle())
    }
}

private extension View {
    @ViewBuilder func zoomGlass() -> some View {
        if #available(macOS 26, *) { glassEffect(.regular.interactive(), in: Capsule()) } else { glassCapsule() }
    }
}

// MARK: - 旋转校正手柄

/// 旋转校正：-3° … +3° 的刻度尺，拖动手柄微调画布的水平度。
/// 相对拖动（按下不跳变），整条尺 6°，约 0.014° / 点；靠近 0° 时吸附。
/// 手柄每移动一点，画布立即旋转，裁剪边界随之重新求解（见 AppModel.setAngle）。
struct StraightenDial: View {
    @EnvironmentObject var model: AppModel
    private let trackWidth: CGFloat = 440
    private static let knobWidth: CGFloat = 34

    // 渲染前拼接校正（草图）与渲染后共用同一个旋转条：只是角度的读写落在不同的地方
    private var pre: Bool { model.draft != nil }
    private var angle: Double { pre ? model.preAngle : model.angle }
    private func setAngle(_ v: Double, ending: Bool = false) {
        if pre {
            var a = min(max(v, -AppModel.maxAngle), AppModel.maxAngle)
            a = (a * 100).rounded() / 100
            if abs(a) < 0.005 { a = 0 }
            if a != model.preAngle { model.preAngle = a; model.rerenderDraft() }
        } else {
            model.setAngle(v, ending: ending)
        }
    }
    private func resetAngle() { model.beginUndo(); setAngle(0, ending: true); model.endUndo() }

    var body: some View {
        HStack(spacing: 12) {
            Text(angle == 0 ? "0.00°" : String(format: "%+.2f°", -angle))   // 读数跟手柄位置一致：手柄在右为正
                .font(.callout.monospacedDigit())
                .frame(width: 64, height: 28)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            ruler
                .padding(.horizontal, -Self.knobWidth / 2)   // 手柄两端的半个手柄宽只用于响应鼠标，不占布局位置，刻度尺与左右两侧等距
            // 系统玻璃按钮（与其他按钮同款）；宽度与左侧角度读数一致，左右对称
            Button { resetAngle() } label: {
                Text(L10n.t("还原", "Reset")).font(.callout).frame(maxWidth: .infinity, maxHeight: .infinity)   // 内容撑满，按钮外形由下面的固定尺寸决定
            }
            .glassButton()
            .buttonBorderShape(.capsule)
            .frame(width: 64, height: 28)   // 与左侧角度读数是同一个尺寸常量，不靠系统内边距去凑
            .disabled(angle == 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 48)
        .glassCapsule()
        .fixedSize()
    }

    /// 相对拖动。用全局坐标：手柄随角度移动，局部坐标下的位移会被抵消。
    /// 尺与手柄上各挂一份（手柄是按钮，可能先接管鼠标）；两份算出的角度相同，重复触发无副作用。
    private func drag(width w: CGFloat) -> some Gesture {
        let range = AppModel.maxAngle
        return DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { v in
                if !pre { model.cancelAngleAnimation() }
                if model.angleDragBase == nil { model.angleDragBase = angle; model.beginUndo() }
                if !pre && !model.angleDragging { model.angleDragging = true }
                let base = model.angleDragBase ?? angle
                var a = base - Double(v.translation.width / w) * 2 * range   // 向右拖 = 逆时针（角度减小）
                if abs(a) < 0.03 { a = 0 }
                setAngle(a)
            }
            .onEnded { _ in
                model.angleDragBase = nil
                if !pre { model.angleDragging = false }
                setAngle(angle, ending: true)
                model.endUndo()
            }
    }

    private var ruler: some View {
        let range = AppModel.maxAngle
        return GeometryReader { geo in
            // 刻度尺两端各留出半个手柄宽：手柄拉到端点时整个手柄仍在这个区域内，整块都能响应鼠标
            let inset = Self.knobWidth / 2
            let w = geo.size.width - 2 * inset
            let frac = CGFloat((range - angle) / (2 * range))   // 与拖动方向一致：角度为负时手柄在右侧
            ZStack(alignment: .leading) {
                Canvas { ctx, size in
                    let steps = Int((range * 2 * 10).rounded())        // 每 0.1° 一格
                    for i in 0...steps {
                        let x = inset + CGFloat(i) / CGFloat(steps) * w
                        let isZero = i == steps / 2
                        let major = i % 5 == 0                          // 每 0.5° 一条长刻度
                        let len: CGFloat = isZero ? 22 : (major ? 14 : 8)
                        var p = Path()
                        p.move(to: CGPoint(x: x, y: (size.height - len) / 2))
                        p.addLine(to: CGPoint(x: x, y: (size.height + len) / 2))
                        ctx.stroke(p, with: .color(Color.primary.opacity(isZero ? 1.0 : (major ? 0.65 : 0.38))),
                                   lineWidth: isZero ? 1.5 : 1)
                    }
                }
                GlassKnob()
                    .frame(width: Self.knobWidth, height: 36)
                    .offset(x: frac * w)
                    .simultaneousGesture(drag(width: w))
            }
            .frame(width: geo.size.width, height: geo.size.height)   // 画布与响应区取整个宽度（含两端的半个手柄），刻度才不会被裁掉
            .contentShape(Rectangle())
            .simultaneousGesture(drag(width: w))
            // 双击刻度尺任意位置回到 0°
            .highPriorityGesture(
                TapGesture(count: 2).onEnded {
                    model.angleDragBase = nil
                    resetAngle()
                }
            )
        }
        .frame(width: trackWidth + Self.knobWidth, height: 38)
    }
}

/// 旋转手柄的玻璃滑块：新系统为交互式玻璃，旧系统为白色胶囊
struct GlassKnob: View {
    /// 新系统直接用系统的玻璃按钮，按压高亮与其他按钮完全一致；拖动由外层手势处理
    var body: some View {
        if #available(macOS 26, *) {
            // 普通系统玻璃，带一层浅白（非强调色），保留玻璃质感与按压效果
            Button {} label: { Color.clear.frame(width: 2, height: 16) }
                .buttonStyle(.glass)
                .tint(Color.white.opacity(0.5))
                .buttonBorderShape(.capsule)
                .controlSize(.regular)
        } else {
            Capsule().fill(Color.white)
                .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
        }
    }
}

/// 底栏按钮标签：图标正常显示，与文字在同一水平中线（HStack 居中）
struct CenteredLabel: View {
    let title: String, symbol: String
    init(_ title: String, _ symbol: String) { self.title = title; self.symbol = symbol }
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(title)
        }
        .lineLimit(1)
        .frame(height: barLabelHeight)
    }
}
