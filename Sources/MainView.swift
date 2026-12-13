import SwiftUI
import AppKit

struct MainView: View {
    @EnvironmentObject var model: AppModel

    /// 不用 NavigationSplitView：它会自动带系统工具栏和「收起侧边栏」按钮，而顶栏与侧边栏都是自绘的，
    /// 用 HStack 就从源头没有这个按钮。侧边栏宽度固定（不可拖动）。
    private static let sidebarWidth: CGFloat = 280

    var body: some View {
        HStack(spacing: 0) {
            SidebarView()
                .frame(width: Self.sidebarWidth)
                .frame(maxHeight: .infinity)
                .background(SidebarMaterial().ignoresSafeArea())   // 材质铺到窗口最顶端，连标题栏位置也是同一块
            .alert(L10n.t("部分照片证据不足", "Weak Match for Some Photos"), isPresented: Binding(get: { !model.forceAsk.isEmpty }, set: { if !$0 { model.answerForce(false) } })) {
                Button(L10n.t("仍要拼接", "Stitch Anyway")) { model.answerForce(true) }
                Button(L10n.t("跳过这些照片", "Skip These Photos"), role: .cancel) { model.answerForce(false) }
            } message: {
                Text(L10n.t(
                    "以下 \(model.forceAsk.count) 张与其他照片的匹配证据不足（共同特征很少或过于集中）：\n\(model.forceAsk.joined(separator: "、"))\n\n仍要拼接的话，会按现有的少量匹配强行对齐，可能出现错位或鬼影；跳过则只拼其余照片。",
                    "The following \(model.forceAsk.count) photo(s) have weak feature matches with the rest (too few or overly clustered):\n\(model.forceAsk.joined(separator: ", "))\n\nForcing alignment may cause misalignment or ghosting. Skip to stitch only the remaining photos."
                ))
            }
            Divider()
            VStack(spacing: 0) {
                TopBar()
                Divider()
                Group {
                    if model.draft != nil {
                        PreRenderView()
                    } else {
                        switch model.detail {
                        case .photos: PhotosView()
                        case .result:
                            if model.result != nil { PreviewPane() } else { PhotosView() }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 切换顶栏选项卡时下方内容整页直接替换；只关掉「由 detail 变化触发」的动画，
                // 不能用 .transaction 一刀切，否则预览底栏分段控件的滑动动画也会被一起吃掉
                .animation(nil, value: model.detail)
            }
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        // 窗口不用系统标题栏，顶栏自己画（见 TopBar）：内容从窗口最顶端开始
        .ignoresSafeArea(.container, edges: .top)
        .alert(L10n.t("有照片未能拼入全景", "Some Photos Could Not Be Stitched"), isPresented: Binding(get: { !model.skippedAlert.isEmpty }, set: { if !$0 { model.skippedAlert = [] } })) {
            Button(L10n.t("好", "OK")) { model.skippedAlert = [] }
        } message: {
            Text(L10n.t(
                "以下 \(model.skippedAlert.count) 张与其他照片找不到足够的共同特征（重叠太少，或画面多为云、水面等缺少细节的区域），已被跳过：\n\(model.skippedAlert.joined(separator: "、"))\n\n可以补拍重叠更多的照片，或删除这些照片后重新合成。",
                "The following \(model.skippedAlert.count) photo(s) could not be matched to the others (too little overlap or featureless areas like clouds/water) and were skipped:\n\(model.skippedAlert.joined(separator: ", "))\n\nTry capturing photos with more overlap, or remove these photos and stitch again."
            ))
        }
    }
}

/// 侧边栏背景：比 .sidebar 更浅的系统材质（.sidebar 铺满整列会是一块偏深的平面灰）
struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .headerView
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// 自绘顶栏：标题靠左、选项卡在整栏正中、按钮靠右；左右边距与下方虚线框一致（14）。
/// 选项卡用 ZStack 叠在整栏中央，居中由布局保证，不依赖系统工具栏。
struct TopBar: View {
    @EnvironmentObject var model: AppModel
    static let height: CGFloat = 52
    @StateObject private var bar = BarMetrics()

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                Text("PanoiseHDR").font(.title2.weight(.bold))
                Spacer(minLength: 0)
                GlassGroup {
                    HStack(spacing: 8) {
                        barIcon("plus", help: L10n.t("添加照片或文件夹", "Add Photos or Folders")) { model.openPanel() }
                            .disabled(model.phase == .running)
                        barIcon("trash", help: L10n.t("清空全部（Esc）", "Clear All (Esc)")) { model.clear() }
                            .disabled(model.phase == .running || model.files.isEmpty)
                        barIcon("list.bullet.rectangle", help: L10n.t("处理日志", "Processing Log")) { model.showLog.toggle() }
                            .popover(isPresented: $model.showLog, arrowEdge: .bottom) { LogView().frame(width: 380, height: 560) }
                    }
                }
            }
            if model.result != nil {
                GlassSegmented(
                    selection: $model.detail,
                    options: [(DetailTab.photos, model.files.isEmpty ? L10n.t("照片", "Photos") : L10n.t("照片 \(model.files.count)", "Photos (\(model.files.count))")),
                              (DetailTab.result, L10n.t("全景", "Panorama"))],
                    height: bar.height, font: .body)
                    .frame(width: 220)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: TopBar.height)
        .onPreferenceChange(BarHeightKey.self) { h in
            if h > 0, abs(h - bar.height) > 0.5 { bar.height = h }
        }
        .background(WindowDragArea())
    }

    private func barIcon(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16)).frame(width: barLabelHeight, height: barLabelHeight)
        }
        .glassButton()
        .buttonBorderShape(.circle)
        .controlSize(.large)   // 与预览底栏的按钮同一尺寸，选项卡高度取自它们的实测高度，于是与底栏一致
        .reportBarHeight()
        .help(help)
    }
}

/// 顶栏空白处可拖动窗口（隐藏了系统标题栏，需要自己提供）
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ v: NSView, context: Context) {}
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.zoom(nil) } else { window?.performDrag(with: event) }   // 双击与系统标题栏一样缩放窗口
        }
    }
}

// MARK: - 侧边栏

struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 36)   // 只给左上角的红黄绿按钮留位置
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsSection(L10n.t("几何", "Geometry")) {
                        SettingsRow(L10n.t("投影方式", "Projection")) {
                            GlassMenu(selection: recompose($model.projection, L10n.t("投影方式", "Projection")), options: Projection.allCases.map { p in
                                // 自动模式合成后，在列表里直接标出这次选了哪种
                                if p == .auto, let r = model.result, !r.projectionName.isEmpty {
                                    return (p, L10n.t("自动·\(r.projectionName)", "Auto · \(r.projectionName)"))
                                }
                                return (p, p.displayName)
                            })
                        }
                        .disabled(model.phase == .running)
                        SettingsHint(projectionHint)
                        SettingsRow(L10n.t("渲染前拼接校正", "Pre-Render Adjust")) {
                            GlassSwitch(isOn: recompose($model.preAdjust, L10n.t("渲染前拼接校正", "Pre-Render Adjust")), label: L10n.t("渲染前拼接校正", "Pre-Render Adjust"))
                        }
                        .disabled(model.phase == .running)
                        SettingsHint(L10n.t("先在草图上校正旋转和地平线，之后的对齐会更准。裁剪框不是最终结果。", "Adjust rotation and horizon on a draft before rendering for tighter alignment. The preview crop is approximate."))
                    }

                    SettingsSection(L10n.t("色彩", "Color")) {
                        SettingsRow(L10n.t("曝光复原", "Exposure Recovery")) {
                            GlassSwitch(isOn: recompose($model.exposureOptimize, L10n.t("曝光复原", "Exposure Recovery"), keepsAdjust: true), label: L10n.t("曝光复原", "Exposure Recovery"))
                        }
                        .disabled(model.phase == .running)
                        SettingsHint(L10n.t("恢复原场景的真实曝光，包括暗角与高光；\n关闭则按默认统一曝光算法。", "Restores true scene exposure including vignettes and highlights;\nturn off for standard uniform exposure blending."))
                        Collapsible(expanded: model.exposureOptimize) {
                            CommitSlider(title: L10n.t("光源亮度", "Light Sources"), value: recompose($model.lightStrength, L10n.t("光源亮度", "Light Sources"), keepsAdjust: true), range: 0.4...1)
                                .help(L10n.t("灯、LED 屏等光源恢复到原片亮度的程度。100% = 与曝光最亮的原片相同。", "How much lamps, LED screens, and other light sources recover toward their original brightness. 100% matches the brightest source photo."))
                                .disabled(model.phase == .running)
                            CommitSlider(title: L10n.t("反射面亮度", "Lit Surfaces"), value: recompose($model.surfaceStrength, L10n.t("反射面亮度", "Lit Surfaces"), keepsAdjust: true), range: 0.4...1)
                                .help(L10n.t("被照亮的墙面、屋顶等高光恢复到原片亮度的程度。", "How much illuminated walls, roofs, and other reflective highlights recover toward original brightness."))
                                .disabled(model.phase == .running)
                        }
                        SettingsRow(L10n.t("消除色彩断层", "Debanding")) {
                            GlassSwitch(isOn: recompose($model.deband, L10n.t("消除色彩断层", "Debanding"), keepsAdjust: true), label: L10n.t("消除色彩断层", "Debanding"))
                        }
                        .disabled(model.phase == .running)
                        SettingsHint(L10n.t("抹平天空等平滑区域的色彩台阶，不影响边缘与纹理。", "Smooths tonal banding in skies and gradients without blurring edges or textures."))
                    }

                    SettingsSection(L10n.t("输出", "Output")) {
                        SettingsRow(L10n.t("分辨率", "Resolution")) {
                            GlassMenu(selection: recompose($model.scale, L10n.t("分辨率", "Resolution")), options: [(1.0, L10n.t("原始 100%", "Original 100%")), (0.75, "75%"), (0.5, "50%")])
                        }
                        .disabled(model.phase == .running)
                        SettingsRow(L10n.t("格式", "Format")) {
                            GlassSegmented(selection: $model.format, options: OutputFormat.allCases.map { ($0, $0.rawValue) })
                        }
                        .disabled(model.phase == .running)
                        if model.format == .heic {
                            SettingsRow(L10n.t("位深", "Bit Depth")) {
                                GlassMenu(selection: $model.bitDepth, options: [
                                    (.auto, L10n.t("自动 · \(model.tenBit ? 10 : 8) 位", "Auto · \(model.tenBit ? 10 : 8)-bit")),
                                    (.ten, L10n.t("10 位", "10-bit")), (.eight, L10n.t("8 位", "8-bit")),
                                ])
                                .help(L10n.t(
                                    "自动：按源图片最高位深选择；8 位原片输出 8 位，更高位深输出 10 位。无法读取时使用 10 位。开启「消除色彩断层」时用 10 位（8 位编码会让平滑的天空重新出现台阶）。JPEG 固定为 8 位。",
                                    "Auto selects the highest source bit depth (8-bit for 8-bit sources, 10-bit for higher or unknown, and always 10-bit when Debanding is enabled to prevent banding from reappearing). JPEG is always 8-bit."
                                ))
                            }
                            .disabled(model.phase == .running)
                        }
                        // 质量单独一行：滑块占满整行宽度
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(L10n.t("质量", "Quality"))
                                Spacer()
                                Text("\(Int((model.quality * 100).rounded()))%")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            Slider(value: $model.quality, in: 0.3...0.95, step: 0.05)
                                .labelsHidden()
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 10)
                        .disabled(model.phase == .running)
                    }

                    SettingsSection(L10n.t("性能", "Performance")) {
                        SettingsRow(L10n.t("节能模式", "Power Saving")) {
                            GlassSwitch(isOn: $model.ecoMode, label: L10n.t("节能模式", "Power Saving"))
                        }
                        .disabled(model.phase == .running)
                        SettingsHint(L10n.t("优先调用能效核心处理，大幅降低发热与功耗，耗时略长。", "Runs primarily on Efficiency Cores to reduce heat and power draw, with slightly longer stitching time."))
                    }
                }
                // 滑块展开 / 收起时，下面的设置项跟着平滑移动
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.3), value: model.exposureOptimize)
                .padding(14)
            }

            VStack(spacing: 10) {
                StatusCard()
                if model.phase == .running {
                    Button { model.cancelRun() } label: {
                        Label(L10n.t("停止合成", "Stop Stitching"), systemImage: "stop.fill").frame(maxWidth: .infinity).barLabel()
                    }
                    .capsuleButton(prominent: true)
                    .tint(.red)
                    .help(L10n.t("停止合成（Esc）", "Stop Stitching (Esc)"))
                } else {
                    Button { model.run() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "wand.and.stars")
                            Text(model.result == nil ? L10n.t("合成全景", "Stitch Panorama") : L10n.t("重新合成", "Re-stitch"))
                            if model.result == nil { Text("(↩)").opacity(0.7) }   // 回车即可开始（已有结果时不响应回车，免得误触丢掉结果）
                        }
                        .frame(maxWidth: .infinity)
                        .barLabel()
                    }
                    .capsuleButton(prominent: true)
                    // 回车由 AppDelegate 的按键监听处理；不用 .keyboardShortcut(.return)——
                    // 那会让它成为窗口的「默认按钮」，按下时的渲染与预览底栏的导出按钮不同
                    .help(model.result == nil ? L10n.t("合成（回车）", "Stitch (Return)") : L10n.t("重新合成（回车是导出）", "Re-stitch (Return exports)"))
                    .disabled(!model.canRun)
                }
            }
            // 下边距与左右边距一致（14）；预览底栏的上下边距同为 14，两边的按钮底边齐平
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .alert(L10n.t("更改「\(model.pendingSetting?.name ?? "")」需要重新合成", "Changing \"\(model.pendingSetting?.name ?? "")\" Requires Re-stitching"), isPresented: Binding(
            get: { model.pendingSetting != nil }, set: { if !$0 { model.pendingSetting = nil } })) {
            Button(L10n.t("重新合成", "Re-stitch")) { let keep = model.pendingSetting?.keepsAdjust ?? false; model.pendingSetting?.apply(); model.pendingSetting = nil; model.run(keepAdjust: keep) }
            Button(L10n.t("只更改设置", "Change Setting Only")) { model.pendingSetting?.apply(); model.pendingSetting = nil }
            Button(L10n.t("取消", "Cancel"), role: .cancel) { model.pendingSetting = nil }
        } message: {
            Text(L10n.t("当前结果是按原来的设置合成的，重新合成后才会生效。", "The current panorama was stitched with the previous setting. Re-stitch to apply this change."))
        }
    }

    /// 需要重新合成才能生效的设置：已有结果时先询问，再决定是否应用并重新合成
    private func recompose<T>(_ b: Binding<T>, _ name: String, keepsAdjust: Bool = false) -> Binding<T> {
        Binding(get: { b.wrappedValue }, set: { new in
            if model.result != nil && model.phase != .running {
                model.pendingSetting = PendingSetting(name: name, keepsAdjust: keepsAdjust, apply: { b.wrappedValue = new })
            } else { b.wrappedValue = new }
        })
    }

    private var projectionHint: String {
        switch model.projection {
        case .auto: return L10n.t("根据视角范围自动选择：约 30° 以内用平面，更宽用柱面。", "Automatically chosen by field of view: Planar under ~30°, Cylindrical for wider scenes.")
        case .planar: return L10n.t("直线保持笔直，适合视角较小的拼接。", "Keeps straight lines straight; best for narrow fields of view.")
        case .cylindrical: return L10n.t("适合水平环视全景，竖直线保持竖直。", "Ideal for horizontal panoramas; keeps vertical lines straight.")
        case .spherical: return L10n.t("适合视角很大或多行拍摄。", "Best for very wide angles or multi-row captures.")
        }
    }
}

/// 抽屉式折叠：内容始终在，动画的是外框高度（0 ↔ 内容高度）并裁剪，
/// 收起时内容被下边缘遮住、下面的控件紧贴边缘上移，两者不会叠在一起；收起后不可点、读屏跳过
struct Collapsible<Content: View>: View {
    let expanded: Bool
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .frame(height: expanded ? nil : 0, alignment: .top)
            .clipped()
            .opacity(expanded ? 1 : 0)
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
    }
}

/// 松手才提交的滑块：拖动时只改显示的数值，松开后才写入（需要重新合成的设置会弹出确认）；取消确认时滑块回到原值
struct CommitSlider: View {
    @EnvironmentObject var model: AppModel
    let title: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    @StateObject private var st = SliderDraft()   // 没有 @State 宏（Command Line Tools），拖动中的值放在 ObservableObject 里
    var body: some View {
        let shown = st.draft ?? value.wrappedValue
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((shown * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { st.draft ?? value.wrappedValue }, set: { st.draft = $0 }), in: range, step: 0.05) { editing in
                guard !editing, let d = st.draft else { return }
                if abs(d - value.wrappedValue) > 1e-6 { value.wrappedValue = d }
                if model.pendingSetting == nil { st.draft = nil }
            }
            .labelsHidden()
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .onReceive(model.$pendingSetting) { if $0 == nil { st.draft = nil } }
    }
}

final class SliderDraft: ObservableObject { @Published var draft: Double? }

/// 设置项下方的说明
struct SettingsHint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.bottom, 8)
    }
}

struct StatusCard: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            switch model.phase {
            case .idle:
                HStack(spacing: 10) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(model.files.count < 2 ? L10n.t("添加至少两张有重叠的照片", "Add at least 2 overlapping photos") : L10n.t("已就绪：\(model.files.count) 张照片", "Ready: \(model.files.count) photos"))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            case .running:
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(model.stage).font(.callout).lineLimit(1).truncationMode(.tail)
                        Spacer()
                        Text("\(Int(model.progress * 100))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ProgressView(value: model.progress).progressViewStyle(.linear)
                        .frame(height: 6)   // 固定高度，去掉系统自带的上下留白，底边才能与其他提示对齐
                }
            case .done:
                VStack(alignment: .leading, spacing: 8) {
                    // 黄色提示单独一行，在“图标 + 合成完成”整行的上方
                    if let r = model.result, !r.skipped.isEmpty {
                        Text(L10n.t("⚠️ 已跳过 \(r.skipped.count) 张无法连接的照片：\(r.skipped.joined(separator: "、"))", "⚠️ Skipped \(r.skipped.count) unmatched photo(s): \(r.skipped.joined(separator: ", "))"))
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.t("合成完成", "Stitching Complete")).font(.callout.weight(.medium))
                            if let r = model.result {
                                Text(L10n.t("\(r.width) × \(r.height)\(r.hasHDR ? " · HDR" : "") · \(String(format: "%.0f", model.elapsed)) 秒", "\(r.width) × \(r.height)\(r.hasHDR ? " · HDR" : "") · \(String(format: "%.0f", model.elapsed))s"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            case .failed:
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title3)
                    Text(model.stage).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
        // 状态区不再使用玻璃卡片；去掉卡片内边距，下边距收小，让按钮更靠近状态文字
        // 固定高度、内容贴底：待命提示、进度条、完成/失败的底边都在同一条线上，切换时按钮和状态不跳动
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .bottomLeading)
        .padding(.horizontal, 4)
        .padding(.top, 8)
        .padding(.bottom, 4)   // 进度条抬高一点，其他提示统一按它的底边对齐
    }
}

// MARK: - 侧边栏设置组件

/// 右侧控件统一宽度，左右边缘对齐
private let settingsControlWidth: CGFloat = 120
/// 右侧控件统一高度（分段、开关、菜单一致）
let settingsControlHeight: CGFloat = 28
/// 预览底栏与左下「合成」按钮共用的按钮高度：所有胶囊按钮、分段、缩放控件同高，才能上下边对齐
let barButtonHeight: CGFloat = 32
/// 玻璃按钮的内容高度：不同 SF Symbol 的字形高度不一样（导出图标比旋转图标高），会把按钮撑得不一样高。
/// 所有按钮的标签都固定为这个高度，按钮的总高度才由系统的内边距统一决定。
let barLabelHeight: CGFloat = 20
extension View {
    func barLabel() -> some View { frame(height: barLabelHeight) }
}

/// 一组设置：标题 + 控件（直接放在面板上） + 说明
struct SettingsSection<Content: View>: View {
    let title: String
    let footer: String?
    @ViewBuilder var content: Content

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.footer = footer; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(spacing: 0) { content }
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// 一行设置：左侧名称，右侧固定宽度的控件
struct SettingsRow<Control: View>: View {
    let label: String
    @ViewBuilder var control: Control
    init(_ label: String, @ViewBuilder control: () -> Control) { self.label = label; self.control = control() }
    var body: some View {
        HStack(spacing: 8) {
            Text(label).lineLimit(1).fixedSize().layoutPriority(1)
            Spacer(minLength: 4)
            control.frame(width: settingsControlWidth, alignment: .trailing)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 40)
    }
}

/// HDR 标记：导入页面的照片卡与预览底栏共用（on = 黄色实心；off = 灰色，仅底栏的开关用）
struct HDRBadge: View {
    var on = true
    var body: some View {
        Text("HDR")
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(on ? Color.yellow.opacity(0.9) : Color.primary.opacity(0.12)))
            .foregroundStyle(on ? Color.black : Color.secondary)
    }
}

/// 分段控件：凹陷轨道 + 玻璃滑块。选中项是一枚透明玻璃，切换时在选项间流动（macOS 26 为原生融合动画）
struct GlassSegmented<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, String)]
    var height: CGFloat = settingsControlHeight
    var font: Font = .callout
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        // 滑块单独一层垫在文字下面，否则玻璃会盖在文字上
        ZStack {
            GeometryReader { geo in
                let n = CGFloat(max(options.count, 1))
                let w = (geo.size.width - 6) / n
                let idx = CGFloat(options.firstIndex { $0.0 == selection } ?? 0)
                SegmentedContainer {
                    SegmentThumb()
                        .frame(width: w, height: geo.size.height - 6)
                        .offset(x: 3 + idx * w, y: 3)
                }
            }
            HStack(spacing: 0) {
                ForEach(options.indices, id: \.self) { i in
                    let (value, title) = options[i]
                    let on = value == selection
                    Button {
                        withAnimation(.snappy(duration: 0.28)) { selection = value }
                    } label: {
                        Text(title)
                            .font(font.weight(on ? .semibold : .regular))
                            .foregroundStyle(on ? Color.white : Color.primary)
                            // 选中项变化时文字颜色 / 字重立即切换，只让滑块做动画；
                            // 只按 on 关动画，不能用 transaction 全关，否则上方滑块展开时文字会跳到新位置，不跟着整体平移
                            .animation(nil, value: on)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .allowsHitTesting(enabled)
        }
        .frame(height: height)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
        .opacity(enabled ? 1 : 0.5)
    }
}

/// 玻璃元素需要在同一容器内才能互相融合
private struct SegmentedContainer<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26, *) { GlassEffectContainer(spacing: 0) { content } } else { content }
    }
}

/// 选中滑块：新系统为交互式玻璃，旧系统为白色胶囊
private struct SegmentThumb: View {
    var body: some View {
        if #available(macOS 26, *) {
            Capsule().fill(.clear)
                .glassEffect(.regular.tint(.accentColor), in: Capsule())
        } else {
            Capsule().fill(Color.accentColor)
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
        }
    }
}

/// 使用系统开关，让 macOS 自己绘制玻璃手柄、按压与拖动效果。
/// 不再叠加自绘白色填充、描边或强制浅色环境，保留系统材质与深浅色适配。
struct GlassSwitch: View {
    @Binding var isOn: Bool
    var label = L10n.t("消除色彩断层", "Debanding")

    var body: some View {
        Toggle("", isOn: $isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(.accentColor)
            .controlSize(.regular)
            .accessibilityLabel(label)
    }
}

/// 下拉菜单：玻璃按钮，显示当前值
struct GlassMenu<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, String)]
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Menu {
            ForEach(options.indices, id: \.self) { i in
                let (value, title) = options[i]
                Button { selection = value } label: {
                    if value == selection { Label(title, systemImage: "checkmark") } else { Text(title) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(options.first { $0.0 == selection }?.1 ?? "").lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(width: settingsControlWidth, height: settingsControlHeight)
            .glassMenuLabel()
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .allowsHitTesting(enabled)
        .opacity(enabled ? 1 : 0.5)
    }
}

// MARK: - Liquid Glass（macOS 26 起；更早的系统保持原来的样式）

/// 让内部的玻璃元素一起渲染、彼此融合
struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26, *) { GlassEffectContainer(spacing: 10) { content } } else { content }
    }
}

extension View {
    /// 系统玻璃按钮（自带按压高亮）、胶囊外形、大号控件（32 点高）。
    /// 预览底栏与左下「合成」按钮都用它，高度一致，与 barButtonHeight 的分段 / 缩放控件对齐。
    @ViewBuilder func capsuleButton(prominent: Bool = false) -> some View {
        if prominent {
            prominentGlassButton().buttonBorderShape(.capsule).controlSize(.large)
        } else {
            glassButton().buttonBorderShape(.capsule).controlSize(.large)
        }
    }

    /// 胶囊玻璃底（缩放控件等）：旧系统为半透明填充
    @ViewBuilder func glassCapsule() -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: Capsule())
        } else {
            background(Capsule().fill(.quaternary.opacity(0.6)))
        }
    }

    /// 下拉菜单的胶囊底：与分段控件轨道一致的凹陷填充，避免玻璃叠玻璃
    func glassMenuLabel() -> some View {
        background(Capsule().fill(Color.primary.opacity(0.07)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
    }

    /// 普通操作按钮
    @ViewBuilder func glassButton() -> some View {
        if #available(macOS 26, *) { buttonStyle(.glass) } else { buttonStyle(.bordered) }
    }

    /// 主要操作按钮
    @ViewBuilder func prominentGlassButton() -> some View {
        if #available(macOS 26, *) { buttonStyle(.glassProminent) } else { buttonStyle(.borderedProminent) }
    }
}

struct LogView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.t("处理日志", "Processing Log")).font(.headline)
                Spacer()
                Button(L10n.t("拷贝", "Copy")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.log.joined(separator: "\n"), forType: .string)
                }
                .disabled(model.log.isEmpty)
            }
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if model.log.isEmpty { Text(L10n.t("暂无日志", "No logs yet")).foregroundStyle(.secondary) }
                        ForEach(Array(model.log.enumerated()), id: \.offset) { i, line in
                            Text(line).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).id(i)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .onAppear { if !model.log.isEmpty { proxy.scrollTo(model.log.count - 1) } }
                .onChange(of: model.log.count) { _, c in if c > 0 { proxy.scrollTo(c - 1) } }
            }
        }
    }
}

// MARK: - 照片

struct PhotosView: View {
    @EnvironmentObject var model: AppModel

    /// 网格排版：每行列数相同、格子同宽同高，间距固定，刚好铺满整行宽度（窗口越宽列数越多，右侧不留空白）。
    /// 每张照片在格子里按原始比例完整显示（不裁切），很宽的全景混进来也一眼能看出来。
    private func layout(for width: CGFloat, gap: CGFloat) -> (cols: Int, cell: CGSize) {
        let asp = model.files.map { min(max(CGFloat($0.aspect), 1), 2) }.sorted()
        let a = asp.isEmpty ? 1.5 : asp[asp.count / 2]
        let target = max(180, min(300, width / 4.5))
        let n = max(1, Int(((width + gap) / (target + gap)).rounded(.down)))
        let cw = ((width - CGFloat(n - 1) * gap) / CGFloat(n)).rounded(.down)
        return (n, CGSize(width: cw, height: (cw / a).rounded(.down)))
    }

    var body: some View {
        ZStack {
            if model.files.isEmpty {
                EmptyDropView()
            } else {
                GeometryReader { geo in
                    let width = max(geo.size.width - 48, 190)
                    let gap = min(24, max(12, width / 60))
                    let (cols, cell) = layout(for: width, gap: gap)
                    let rows = stride(from: 0, to: model.files.count, by: cols).map { Array(model.files.enumerated().dropFirst($0).prefix(cols)) }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(L10n.t("\(model.files.count) 张照片", "\(model.files.count) Photos")).font(.title2.weight(.semibold))
                                if let d = model.files.compactMap(\.date).first {
                                    Text(d.formatted(date: .long, time: .shortened)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                let hdrCount = model.files.filter(\.hdr).count
                                if hdrCount > 0 {
                                    Label(L10n.t("\(hdrCount) 张含 HDR", "\(hdrCount) HDR"), systemImage: "sun.max.fill")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                            }
                            LazyVStack(alignment: .leading, spacing: gap + 4) {
                                ForEach(rows.indices, id: \.self) { r in
                                    HStack(alignment: .top, spacing: gap) {
                                        ForEach(rows[r], id: \.element.id) { it in
                                            PhotoCard(file: it.element, index: it.offset + 1,
                                                      width: cell.width, height: cell.height)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                            Text(L10n.t("按拍摄时间排序 · 顺序不影响拼接 · 继续拖入可添加更多照片", "Sorted by capture time · Order does not affect stitching · Drop more photos to add"))
                                .font(.caption).foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 6)
                        }
                        .padding(24)
                    }
                }
            }
            // 空状态页自带虚线框，拖入时只变色；已有照片时才另画高亮框
            if model.dropTargeted && !model.files.isEmpty {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.accentColor.opacity(0.08)))
                    .padding(14)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard model.phase != .running else { return false }
            model.add(urls)
            return true
        } isTargeted: { model.dropTargeted = $0 }
    }
}

struct EmptyDropView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 128, height: 128)
            VStack(spacing: 6) {
                Text(L10n.t("拖入要拼接的照片", "Drop Photos to Stitch")).font(.title2.weight(.semibold))
                Text(L10n.t("支持 HEIC、JPEG、PNG、TIFF，也可以直接拖入文件夹。\n保留 iPhone 照片的 HDR 增益图与元数据。", "Supports HEIC, JPEG, PNG, TIFF, or folders.\nPreserves iPhone HDR gain maps and metadata."))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            Button { model.openPanel() } label: { Text(L10n.t("选择照片…", "Choose Photos…")).barLabel().padding(.horizontal, 8) }
                .capsuleButton()
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 虚线框四周边距与左侧栏底部按钮一致（14）
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(model.dropTargeted ? Color.accentColor : Color.secondary.opacity(0.4),
                              style: StrokeStyle(lineWidth: model.dropTargeted ? 2.5 : 1.5, dash: [8, 6]))
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.accentColor.opacity(model.dropTargeted ? 0.08 : 0)))
                .padding(14)
        )
    }
}

final class HoverFlag: ObservableObject { @Published var on = false }

struct PhotoCard: View {
    @EnvironmentObject var model: AppModel
    let file: InputFile
    let index: Int
    var width: CGFloat = 200
    var height: CGFloat = 150
    @StateObject private var hover = HoverFlag()
    /// 照片在格子内按原始比例完整显示
    private var fit: CGSize {
        let a = max(CGFloat(file.aspect), 0.05)
        return a >= width / height ? CGSize(width: width, height: (width / a).rounded(.down))
                                   : CGSize(width: (height * a).rounded(.down), height: height)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 照片区域按照片自身比例铺满（无留白，序号 / HDR 角标贴在照片上）：
            // 同一行等高，宽度 = 比例 × 行高
            Rectangle().fill(.quaternary)
                .frame(width: fit.width, height: fit.height)
                .overlay {
                    if let t = file.thumb {
                        Image(nsImage: t).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "photo").font(.largeTitle).foregroundStyle(.tertiary)
                    }
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text("\(index)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }
            .overlay(alignment: .topTrailing) {
                if hover.on && model.phase != .running {
                    Button { model.remove(file) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                    .padding(7)
                    .help(L10n.t("移除", "Remove"))
                } else if file.hdr {
                    HDRBadge().padding(8)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary.opacity(hover.on ? 0.25 : 0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(hover.on ? 0.18 : 0.08), radius: hover.on ? 8 : 4, y: 2)
            .frame(width: width, height: height)

            VStack(alignment: .leading, spacing: 1) {
                Text(file.url.lastPathComponent).font(.callout).lineLimit(1).truncationMode(.middle)
                Text(file.bitDepth.map { L10n.t("\($0) 位", "\($0)-bit") } ?? L10n.t("位深未知", "Unknown depth"))
                    .font(.caption).foregroundStyle(.secondary)
                if let d = file.date {
                    Text(d.formatted(date: .omitted, time: .standard)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width)
        .onHover { hover.on = $0 }
        .animation(.easeOut(duration: 0.15), value: hover.on)
        .contextMenu {
            Button(L10n.t("在 Finder 中显示", "Reveal in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            Button(L10n.t("移除", "Remove"), role: .destructive) { model.remove(file) }.disabled(model.phase == .running)
        }
    }
}
