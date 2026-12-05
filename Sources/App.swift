import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// 注意：Command Line Tools 不含 SwiftUI 宏插件，不能使用 @State / @Observable，状态统一放在 ObservableObject 中。

@main
struct PanoiseHDRApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    private let model = AppModel.shared

    var body: some Scene {
        Window("PanoiseHDR", id: "main") {
            MainView()
                .environmentObject(model)
                .frame(minWidth: 1420, minHeight: 640)   // 低于此宽度时预览底栏放不下
        }
        .defaultSize(width: 1180, height: 760)
        .windowStyle(.hiddenTitleBar)   // 顶栏自绘，不用系统标题栏 / 工具栏
        // 拖到 Dock 图标的文件只交给 AppDelegate 处理；否则 SwiftUI 会为每个文件把窗口重新“打开”一次，窗口反复抖动
        .handlesExternalEvents(matching: [])
        .commands {
            WindowOpener()
            CommandGroup(replacing: .undoRedo) {
                Button(L10n.t("撤销", "Undo")) { AppModel.shared.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                Button(L10n.t("重做", "Redo")) { AppModel.shared.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(after: .newItem) {
                Button(L10n.t("停止 / 清空", "Stop / Clear")) { AppModel.shared.escape() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Esc 只绑菜单快捷键时会被窗口内的响应者先截走，这里直接监听按键
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                  let w = event.window, w.canBecomeMain, !(w is NSPanel), w.attachedSheet == nil,
                  !(w.firstResponder is NSText)       // 输入框编辑中的 Esc 留给输入框
            else { return event }
            let handled: Bool = MainActor.assumeIsolated {
                let m = AppModel.shared
                guard m.phase == .running || m.exporting || !m.files.isEmpty else { return false }
                m.escape()
                return true
            }
            return handled ? nil : event
        }
        // 回车 = 开始合成（渲染前拼接校正页上为「确定并渲染」，有结果时为「导出」）。直接监听按键，而不是给按钮绑 .keyboardShortcut(.return)（那会让它成为「默认按钮」）
        returnMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 36 || event.keyCode == 76,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                  let w = event.window, w.canBecomeMain, !(w is NSPanel), w.attachedSheet == nil,
                  !(w.firstResponder is NSText)       // 输入框编辑中的回车留给输入框
            else { return event }
            let handled: Bool = MainActor.assumeIsolated {
                let m = AppModel.shared
                if m.confirmPre() { return true }      // 渲染前拼接校正页：回车 = 确定并渲染
                if m.result != nil {
                    // 已有结果：回车 = 导出（不再重新合成，误按会丢掉结果）。保存面板是模态的，放到下一轮事件里再开，别嵌在这个监听里
                    guard !m.exporting, m.phase != .running else { return false }
                    DispatchQueue.main.async { AppModel.shared.export() }
                    return true
                }
                guard m.canRun else { return false }
                m.run()
                return true
            }
            return handled ? nil : event
        }
    }
    private var escMonitor: Any?
    private var returnMonitor: Any?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    // 拖到 Dock 图标或「打开方式」
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            AppModel.shared.add(urls)
            // 场景不处理外部事件，带着文件启动时 SwiftUI 不会自动建主窗口，需要自己打开
            if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { AppModel.shared.requestMainWindow() }
        }
    }
}

/// 菜单命令总是存在，借此拿到 SwiftUI 的 openWindow，供 AppDelegate 打开主窗口
struct WindowOpener: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        let open = openWindow
        let _ = DispatchQueue.main.async { AppModel.shared.setWindowOpener { open(id: "main") } }
        CommandGroup(after: .windowArrangement) {}
    }
}

// MARK: - 模型

struct InputFile: Identifiable {
    let id = UUID()
    let url: URL
    let thumb: NSImage?
    let date: Date?
    let hdr: Bool
    let bitDepth: Int?
    /// 缩略图的实际宽高比（已应用方向）；极端比例限制在 1:4 … 4:1，卡片不至于过细过长
    var aspect: CGFloat {
        guard let t = thumb, t.size.width > 0, t.size.height > 0 else { return 4 / 3 }
        return min(max(t.size.width / t.size.height, 0.25), 4)
    }
}

enum Phase { case idle, running, done, failed }
enum DetailTab: String, CaseIterable, Identifiable {
    case photos = "照片", result = "全景"
    var id: String { rawValue }
    var displayName: String { self == .photos ? L10n.t("照片", "Photos") : L10n.t("全景", "Panorama") }
}

enum CropMode: String, CaseIterable, Identifiable {
    case auto = "边界自适应", manual = "手动"
    var id: String { rawValue }
    var displayName: String { self == .auto ? L10n.t("边界自适应", "Auto Fit") : L10n.t("手动", "Manual") }
}

enum OutputBitDepth: String, CaseIterable, Identifiable {
    case auto = "自动", eight = "8 位", ten = "10 位"
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .auto: return L10n.t("自动", "Auto")
        case .eight: return L10n.t("8 位", "8-bit")
        case .ten: return L10n.t("10 位", "10-bit")
        }
    }
}

enum CropHandle {
    case move, left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight

    /// 这个手柄牵动的边（左、右、上、下）；整体移动牵动四条边
    var sides: (l: Bool, r: Bool, t: Bool, b: Bool) {
        switch self {
        case .move: return (true, true, true, true)
        case .left: return (true, false, false, false)
        case .right: return (false, true, false, false)
        case .top: return (false, false, true, false)
        case .bottom: return (false, false, false, true)
        case .topLeft: return (true, false, true, false)
        case .topRight: return (false, true, true, false)
        case .bottomLeft: return (true, false, false, true)
        case .bottomRight: return (false, true, false, true)
        }
    }
}

/// 设置记忆（UserDefaults）
enum Prefs {
    static func set(_ v: Any, _ k: String) { UserDefaults.standard.set(v, forKey: "pref." + k) }
    static func bool(_ k: String) -> Bool? { UserDefaults.standard.object(forKey: "pref." + k) as? Bool }
    static func double(_ k: String) -> Double? { UserDefaults.standard.object(forKey: "pref." + k) as? Double }
    static func string(_ k: String) -> String? { UserDefaults.standard.string(forKey: "pref." + k) }
}

/// 等待用户确认的设置变更（需要重新合成才生效的设置）
struct PendingSetting { let name: String; let keepsAdjust: Bool; let apply: () -> Void }

final class AppModel: ObservableObject {
    @Published var pendingSetting: PendingSetting?
    static let shared = AppModel()

    init() {
        if let v = Prefs.string("projection"), let p = Projection(rawValue: v) { projection = p }
        if let v = Prefs.double("scale") { scale = v }
        if let v = Prefs.bool("deband") { deband = v }
        if let v = Prefs.bool("exposureOptimize") { exposureOptimize = v }
        if let v = Prefs.double("lightStrength") { lightStrength = min(1, max(0.4, v)) }
        if let v = Prefs.double("surfaceStrength") { surfaceStrength = min(1, max(0.4, v)) }
        if let v = Prefs.string("format"), let f = OutputFormat(rawValue: v) { format = f }
        if let v = Prefs.string("bitDepth"), let b = OutputBitDepth(rawValue: v) { bitDepth = b }
        if let v = Prefs.double("quality") { quality = min(0.95, max(0.3, v)) }
        if let v = Prefs.bool("preAdjust") { preAdjust = v }
        updateTransparency()
    }

    // 输入与设置
    @Published var files: [InputFile] = []
    // 左边栏的设置都记忆在 UserDefaults：didSet 写入，init() 读取（init 里赋值不触发 didSet）
    @Published var projection: Projection = .auto { didSet { Prefs.set(projection.rawValue, "projection") } }
    @Published var scale: Double = 1 { didSet { Prefs.set(scale, "scale") } }
    @Published var deband = false { didSet { Prefs.set(deband, "deband") } }
    @Published var exposureOptimize = false { didSet { Prefs.set(exposureOptimize, "exposureOptimize") } }
    // 曝光复原的高光保留比例（光源 / 反射面），见 StitchOptions
    @Published var lightStrength = Double(highlightStrength) { didSet { Prefs.set(lightStrength, "lightStrength") } }
    @Published var surfaceStrength = Double(protectNonEmissive) { didSet { Prefs.set(surfaceStrength, "surfaceStrength") } }
    @Published var format: OutputFormat = .heic { didSet { updateTransparency(); Prefs.set(format.rawValue, "format") } }
    @Published var bitDepth: OutputBitDepth = .auto { didSet { Prefs.set(bitDepth.rawValue, "bitDepth") } }
    /// 保存面板打开时所在的文件夹：与输入（第一张照片）相同，要换位置直接在面板里改
    func exportDirectory(source: URL) -> URL { source.deletingLastPathComponent() }
    // 无法读取位深时保守使用 10 位；混合输入按最高位深选择。
    // 开了「消除色彩断层」也用 10 位：8 位 HEVC 编码会把量化前加的抖动当噪点压掉，抹平的天空又落回 8 位整数级，台阶重现
    var tenBit: Bool {
        switch bitDepth {
        case .auto: return deband || files.isEmpty || files.contains { ($0.bitDepth ?? 10) > 8 }
        case .eight: return false
        case .ten: return true
        }
    }
    // 导出质量按 JPEG 标定，HEIC 自动换算为画质相同的编码器质量（见 OutputFormat.encoderQuality）
    @Published var quality: Double = 0.8 { didSet { Prefs.set(quality, "quality") } }

    // 运行状态
    @Published var phase: Phase = .idle
    @Published var progress: Double = 0
    @Published var stage = ""
    @Published var log: [String] = []
    @Published var showLog = false
    /// 合成完成后弹出的“照片被跳过”提示（非空时显示）
    @Published var skippedAlert: [String] = []
    /// 合成中询问“证据不足的照片仍要拼接吗”（非空时显示对话框）
    @Published var forceAsk: [String] = []
    final class ForceGate: @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        var answer = false
    }
    private var forceGate: ForceGate?
    func answerForce(_ yes: Bool) {
        guard let g = forceGate else { return }
        forceGate = nil; forceAsk = []
        g.answer = yes
        g.sem.signal()
    }
    @Published var dropTargeted = false
    @Published var detail: DetailTab = .photos
    @Published var elapsed: Double = 0

    // 结果与裁剪
    @Published var result: StitchResult?
    @Published var crop = IRect(x0: 0, y0: 0, x1: 1, y1: 1)
    @Published var cropMode: CropMode = .auto { didSet { applyCropMode() } }
    @Published var cropTransparent = false
    @Published var dragging = false
    /// 旋转校正：画布绕中心旋转的角度（度，顺时针为正，-3…3）；裁剪框与导出都在旋转后的画面里
    @Published var angle: Double = 0
    @Published var straighten = false              // 旋转校正面板是否打开

    // MARK: 渲染前拼接校正（旋转 + 地平线）
    /// 拼接点求好后暂停，在低分辨率草图上调旋转与地平线曲线，确定后才渲染
    @Published var preAdjust = true { didSet { Prefs.set(preAdjust, "preAdjust") } }
    @Published var draft: PreDraft?
    @Published var preAngle = 0.0
    @Published var preCurve = HorizonCurve()
    @Published var preImage: CGImage?
    /// 渲染后自动裁剪的预估框（占草图画布的比例）：校正页把框外压暗，所见即渲染后的构图
    @Published var preCrop: CGRect?
    /// 草图在屏幕上占的像素宽（含屏幕倍率）：渲染草图预览不超过它
    var preViewW = 2400
    final class AdjustGate: @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        var answer: PreAdjust?
    }
    private var adjustGate: AdjustGate?
    /// 最近一次确定的渲染前拼接校正：只改色彩设置重新合成时直接沿用（几何不变），不再弹出校正页
    private var lastPre: PreAdjust?
    func answerAdjust(_ a: PreAdjust?) {
        guard let g = adjustGate else { if a == nil { endPre() }; return }
        adjustGate = nil
        if a == nil { endPre() } else { preConfirmed = true }   // 确定：留在校正页（画面冻结、控件禁用），拼接完成后再离开
        if let a { lastPre = a }
        g.answer = a
        g.sem.signal()
    }
    /// 回车 = 「确定并渲染」：只在渲染前拼接校正页、尚未确定时有效，返回是否已处理
    @discardableResult
    func confirmPre() -> Bool {
        guard draft != nil, !preConfirmed, adjustGate != nil else { return false }
        answerAdjust(PreAdjust(angle: preAngle, curve: preCurve))
        return true
    }
    /// 确定之后：草图页保持显示直到拼接结束
    @Published var preConfirmed = false
    func endPre() { draft = nil; preImage = nil; preCrop = nil; preConfirmed = false }
    func rerenderDraft() {
        guard !preConfirmed else { return }
        guard let d = draft else { return }
        preImage = d.render(angle: preAngle, curve: preCurve, maxW: preViewW)
        preCrop = d.predictedCrop(angle: preAngle, curve: preCurve)
    }

    // MARK: 撤销（⌘Z）：旋转与地平线校正
    /// 校正状态快照：渲染前拼接校正页记 preAngle / preCurve，渲染后记 angle / 已应用的地平线曲线
    struct AdjustSnap: Equatable { var angle: Double; var curve: HorizonCurve }
    private var undoStack: [AdjustSnap] = []
    private var undoPending: AdjustSnap?
    private var redoStack: [AdjustSnap] = []
    private var undoInPre: Bool { draft != nil && !preConfirmed }
    private var currentSnap: AdjustSnap {
        undoInPre ? AdjustSnap(angle: preAngle, curve: preCurve) : AdjustSnap(angle: angle, curve: appliedHorizon)
    }
    /// 一次修改开始前调用，记下当时的状态；结束时调用 endUndo，状态确实变了才入栈（一次拖动 = 一步撤销）
    func clearUndo() { undoStack = []; redoStack = []; undoPending = nil }
    func beginUndo() { if undoPending == nil { undoPending = currentSnap } }
    func endUndo() {
        if let p = undoPending, p != currentSnap { undoStack.append(p); redoStack = []; if undoStack.count > 100 { undoStack.removeFirst() } }
        undoPending = nil
    }
    func undo() {
        guard phase != .running || undoInPre, !preConfirmed, let s = undoStack.popLast() else { return }
        undoPending = nil
        redoStack.append(currentSnap)
        applySnap(s)
    }
    func redo() {
        guard phase != .running || undoInPre, !preConfirmed, let s = redoStack.popLast() else { return }
        undoPending = nil
        undoStack.append(currentSnap)
        applySnap(s)
    }
    private func applySnap(_ s: AdjustSnap) {
        if undoInPre {
            preAngle = s.angle; preCurve = s.curve
            rerenderDraft()
        } else {
            guard result != nil else { return }
            if s.curve != appliedHorizon {
                horizon = s.curve
                if horizonEditing { horizonChanged() }
                commitHorizon()
            }
            if s.angle != angle { cancelAngleAnimation(); setAngle(s.angle, ending: true) }
        }
    }

    // MARK: 手动地平线校正
    /// 地平线校正是否打开：打开时在裁剪框内显示一条可拉动的曲线
    @Published var horizonEditing = false
    /// 正在编辑的曲线（草稿）；点「确定」后才变成已应用的曲线
    @Published var horizon = HorizonCurve()
    /// 已应用到预览、裁剪与导出的曲线
    private(set) var appliedHorizon = HorizonCurve()
    /// 编辑期间显示的低分辨率预览（按草稿曲线平移）
    @Published var editSDR: CGImage?
    /// 曲线的显示基线（输出画面像素）：第一次点下的位置，通常就是地平线所在的高度
    @Published var horizonBaseline = 0.0
    /// 按曲线平移后的预览（nil = 用原预览）
    @Published var warpedSDR: CGImage?
    @Published var warpedHDR: CGImage?
    /// 拖动幅度与实际位移之比：手柄拖 4 个像素，画面只移 1 个，便于做非常轻微的调整
    static let horizonGain = 0.25
    private var horizonDragIndex: Int?
    private var editTargetW = 1500
    /// 画布在屏幕上占的像素宽度（含缩放与屏幕倍率）：低分辨率预览以此为准，和裁剪框看到的清晰度一致
    private func screenCanvasWidth(_ r: StitchResult) -> Int {
        let fr = displayFrame(r)
        let pad = Double(AppModel.previewPad)
        let s = min(max(1, Double(previewViewport.width) - 2 * pad) / Double(fr.w), max(1, Double(previewViewport.height) - 2 * pad) / Double(fr.h))
        let backing = Double(NSScreen.main?.backingScaleFactor ?? 2)
        return Int(Double(r.width) * s * zoom * backing)
    }
    private var horizonDragDX = 0.0
    private var horizonDragStartY = 0.0
    private var horizonDragStartV = 0.0
    private var warpToken = 0

    /// 输出画面坐标 → 画布列位置（占画布宽度的比例）
    func canvasFraction(frameX fx: Double, frameY fy: Double) -> Double? {
        guard let r = result else { return nil }
        let f = r.frameSize(angle: angle)
        let t = angle * Double.pi / 180
        let dx = fx - Double(f.w) / 2, dy = fy - Double(f.h) / 2
        let sx = cos(t) * dx + sin(t) * dy + Double(r.width) / 2
        return min(max(sx / Double(r.width), 0), 1)
    }

    /// 画布列位置 → 输出画面 x（同一高度 fy 上）
    func frameX(canvasFraction x: Double, frameY fy: Double) -> Double {
        guard let r = result else { return 0 }
        let f = r.frameSize(angle: angle)
        let t = angle * Double.pi / 180
        let dy = fy - Double(f.h) / 2
        let sx = x * Double(r.width)
        return (sx - Double(r.width) / 2 - sin(t) * dy) / cos(t) + Double(f.w) / 2
    }

    /// 在裁剪框内按下：靠近已有锚点就拖它，否则在该处新建一个（初值取当前曲线，不改变形状）
    func horizonDown(frameX fx: Double, frameY fy: Double) {
        guard let x = canvasFraction(frameX: fx, frameY: fy) else { return }
        beginUndo()
        if horizon.anchors.isEmpty { horizonBaseline = fy }
        let g = horizon.grab(at: x)
        horizonDragIndex = g.index
        horizonDragStartY = fy
        horizonDragStartV = horizon.anchors[g.index].v
        horizonDragDX = g.dx
    }

    func horizonDragged(frameX fx: Double, frameY fy: Double) {
        guard let r = result, let i = horizonDragIndex, i < horizon.anchors.count else { return }
        // 向下拖 = 内容下移；手柄移动量按 horizonGain 折算成画面位移；左右拖动移动锚点
        let dv = Self.horizonGain * (fy - horizonDragStartY) / Double(r.height)
        let x = canvasFraction(frameX: fx, frameY: horizonBaseline).map { $0 + horizonDragDX }
        horizon.move(i, x: x, v: horizonDragStartV + dv)
        horizonChanged()
    }

    func horizonReleased() {
        horizonDragIndex = nil
        // 接近 0 的锚点没有作用，去掉
        horizon.pruneZero()
        horizonChanged()
        commitHorizon()
        endUndo()
    }

    /// 双击：去掉离点击位置最近的锚点
    func horizonRemove(frameX fx: Double, frameY fy: Double) {
        beginUndo(); defer { endUndo() }
        guard let x = canvasFraction(frameX: fx, frameY: fy), horizon.removeNearest(to: x) else { return }
        horizonDragIndex = nil
        horizonChanged()
        commitHorizon()
    }

    func clearHorizon() {
        beginUndo(); defer { endUndo() }
        horizon = HorizonCurve()
        horizonDragIndex = nil
        horizonChanged()
        commitHorizon()
    }

    /// 草稿变了：只重新平移低分辨率预览（很快）；裁剪、完整预览与导出在松手后提交（commitHorizon）
    private func horizonChanged() {
        guard let r = result else { return }
        editSDR = r.warpedLow(horizon, targetW: editTargetW)
    }

    /// 进入地平线校正：从已应用的曲线开始，在低分辨率预览上编辑
    func beginHorizonEdit() {
        guard let r = result else { return }
        horizon = appliedHorizon
        horizonDragIndex = nil
        horizonEditing = true
        editTargetW = screenCanvasWidth(r)
        editSDR = r.warpedLow(horizon, targetW: editTargetW)
    }

    /// 退出地平线校正：曲线在每次拖动 / 删除 / 清除后已经应用，这里只关闭编辑状态
    func endHorizonEdit() {
        horizonDragIndex = nil
        horizonEditing = false
        if appliedHorizon.isIdentity { editSDR = nil }
    }

    /// 把当前曲线应用到裁剪求解器、完整预览与导出；边界自适应时裁剪随之更新。每次拖动结束、双击删除、清除曲线后自动调用，不需要「确定」
    private func commitHorizon() {
        guard let r = result else { return }
        horizon.anchors.removeAll { abs($0.v) < 1e-5 && horizonDragIndex == nil }
        appliedHorizon = horizon
        // 编辑用的小图保留到完整预览生成好再换掉，避免中间闪一下未校正的原图
        if appliedHorizon.isIdentity { editSDR = nil }
        r.setCurve(appliedHorizon)
        updateWarpedPreview()
        if cropMode == .auto {
            clearLockedSides()
            let f = r.frameSize(angle: angle)
            crop = r.optimalCrop(angle: angle) ?? IRect(x0: 0, y0: 0, x1: f.w, y1: f.h)
            cropTransparent = false
        }
        updateTransparencyInBackground()
    }

    /// 在后台按已应用的曲线重新生成完整预览（含 HDR），只保留最新一次请求的结果
    private func updateWarpedPreview() {
        guard let r = result else { return }
        warpToken += 1
        if appliedHorizon.isIdentity { warpedSDR = nil; warpedHDR = nil; return }
        let token = warpToken, c = appliedHorizon
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let w = r.warpedPreview(c)
            DispatchQueue.main.async {
                guard let self, self.warpToken == token, self.result === r else { return }
                self.warpedSDR = w.sdr; self.warpedHDR = w.hdr
                if self.horizonDragIndex == nil { self.editSDR = nil }   // 正在拖动时仍用小图实时预览
            }
        }
    }

    private func resetHorizon() {
        horizon = HorizonCurve(); appliedHorizon = HorizonCurve(); horizonEditing = false; horizonDragIndex = nil
        clearUndo()
        warpToken += 1; warpedSDR = nil; warpedHDR = nil; editSDR = nil
    }
    private var angleTimer: Timer?
    func cancelAngleAnimation() {
        finishFrameTransition()
        angleTimer?.invalidate(); angleTimer = nil
    }

    /// 带动画回到 0°：按缓出曲线逐帧转动画布（期间与拖手柄一样，裁剪框不动），结束时才按当前模式重新求裁剪
    func animateAngleToZero() {
        guard result != nil, angle != 0 else { return }
        cancelAngleAnimation()
        let start = angle, t0 = CACurrentMediaTime(), duration = 0.3
        angleDragBase = nil
        angleDragging = true
        angleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                let p = min((CACurrentMediaTime() - t0) / duration, 1)
                let e = 1 - pow(1 - p, 3)
                self.setAngle(start * (1 - e))
                if p >= 1 {
                    t.invalidate(); self.angleTimer = nil
                    self.angleDragging = false
                    self.setAngle(0, ending: true)
                }
            }
        }
    }

    private var angleCropStale = false                // 拖手柄期间裁剪框没动，松手时需要补一次求解
    @Published var angleDragging = false           // 正在拖旋转手柄：预览上叠加网格，方便对齐观察
    static let maxAngle = 3.0
    /// 当前正在被拖的边（左、右、上、下）：裁剪框的绘制让这些边立即跟手，其余边平滑过渡
    private(set) var dragSides = (l: false, r: false, t: false, b: false)
    /// 边界自适应下「锁边」：手动拖过的边被锁住，之后其余边自适应、旋转重新求解时都不再动它
    private(set) var lockedSides = (l: false, r: false, t: false, b: false)
    private var dragIsMove = false
    func clearLockedSides() { lockedSides = (false, false, false, false) }

    /// 裁剪框的最小边长（画布像素）：不小于 32，且随画布大小增大
    private static func minCropSize(_ f: (w: Int, h: Int)) -> Int {
        Int(max(32, Double(max(f.w, f.h)) * 0.02).rounded(.up))
    }
    var angleDragBase: Double?                     // 拖动手柄开始时的角度（相对拖动用，不参与界面刷新）
    /// 只有屏幕支持 EDR 才能如实显示 HDR；SDR 屏上显示 HDR 内容会被剪切成过曝
    static var screenSupportsHDR: Bool {
        NSScreen.screens.contains { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.5 }
    }
    @Published var showHDR = AppModel.screenSupportsHDR
    @Published var zoom: Double = 1        // 预览缩放：1 = 页宽
    static let maxZoom = 4.0
    @Published var exporting = false
    @Published var lastExport: URL?
    @Published var lastExportSize: Int64 = 0
    @Published var exportError: String?
    private var openMainWindow: (() -> Void)?
    private var mainWindowPending = false
    /// 打开主窗口；启动早期还没拿到 openWindow 时先记下，拿到后再开
    func requestMainWindow() {
        if let open = openMainWindow { open() } else { mainWindowPending = true }
    }
    func setWindowOpener(_ open: @escaping () -> Void) {
        openMainWindow = open
        if mainWindowPending { mainWindowPending = false; open() }
    }
    private var dragStart: IRect?

    var canRun: Bool { files.count >= 2 && phase != .running }

    // MARK: 输入

    func add(_ urls: [URL]) {
        var found: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                let items = (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
                found += items.filter { supportedExtensions.contains($0.pathExtension.lowercased()) }
            } else if supportedExtensions.contains(u.pathExtension.lowercased()) {
                found.append(u)
            }
        }
        let existing = Set(files.map { $0.url.standardizedFileURL })
        for u in found where !existing.contains(u.standardizedFileURL) {
            let meta = readMeta(u)
            files.append(InputFile(url: u, thumb: Self.thumbnail(u), date: meta.date,
                                   hdr: hasGainMap(u), bitDepth: meta.bitDepth))
        }
        files.sort {
            if let a = $0.date, let b = $1.date, a != b { return a < b }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        detail = .photos
    }

    func remove(_ f: InputFile) { files.removeAll { $0.id == f.id } }

    func clear() {
        cancelExport()
        endPre()
        files = []; result = nil; log = []; phase = .idle; progress = 0; stage = ""
        lastExport = nil; detail = .photos
        angle = 0; straighten = false; resetHorizon()
        sharedCIContext.clearCaches(); exportCIContext.clearCaches()
    }

    private static func thumbnail(_ url: URL) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func openPanel() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.allowedContentTypes = [.image, .folder]
        p.message = L10n.t("选择要拼接的照片或文件夹", "Select photos or folders to stitch")
        if p.runModal() == .OK { add(p.urls) }
    }

    // MARK: 合成

    /// keepAdjust：只改了色彩设置（曝光复原 / 消除色彩断层）重新合成时，沿用之前的渲染前拼接校正、旋转与地平线校正
    func run(keepAdjust: Bool = false) {
        guard canRun else { return }
        let keepPre = keepAdjust && result != nil ? lastPre : nil
        let keepAngle = keepAdjust && result != nil ? angle : 0
        let keepHorizon = keepAdjust && result != nil ? appliedHorizon : HorizonCurve()
        if !keepAdjust { lastPre = nil }
        let urls = files.map(\.url)
        var opt = StitchOptions()
        opt.projection = projection
        opt.scale = scale
        opt.deband = deband
        opt.exposureRecovery = exposureOptimize
        opt.lightStrength = Float(lightStrength)
        opt.surfaceStrength = Float(surfaceStrength)
        let preAdjustOn = preAdjust
        phase = .running; progress = 0; log = []; stage = L10n.t("准备中", "Preparing"); result = nil; lastExport = nil
        let start = Date()
        let flag = CancelFlag()
        runFlag = flag
        let waits = WaitClock()   // 与 Stitcher 共用：等用户确认 / 校正的时间不计入耗时
        Task.detached(priority: .userInitiated) {
            let stitcher = Stitcher(urls: urls, options: opt, waitClock: waits) { msg, p in
                DispatchQueue.main.async {
                    let m = AppModel.shared
                    guard m.runFlag === flag else { return }   // 已停止：后台剩余的进度不再显示
                    if !msg.isEmpty {
                        m.log.append(String(format: "[%5.1fs] ", Date().timeIntervalSince(start) - waits.seconds) + msg)
                        if !msg.hasPrefix("  ") { m.stage = msg }
                    }
                    if p >= 0 { m.progress = max(m.progress, p) }   // 多线程汇报的子进度到达顺序不定，进度条只前进不后退
                }
            }
            stitcher.isCancelled = { flag.isSet }
            stitcher.askForce = { names in
                let gate = ForceGate()
                DispatchQueue.main.async {
                    let m = AppModel.shared
                    guard m.runFlag === flag else { gate.sem.signal(); return }   // 已停止
                    m.forceGate = gate; m.forceAsk = names
                }
                gate.sem.wait()
                return gate.answer
            }
            if preAdjustOn {
                stitcher.askAdjust = { d in
                    if let keepPre { return keepPre }
                    let gate = AdjustGate()
                    DispatchQueue.main.async {
                        let m = AppModel.shared
                        guard m.runFlag === flag else { gate.sem.signal(); return }   // 已停止
                        m.adjustGate = gate
                        m.preAngle = 0; m.preCurve = HorizonCurve()
                        m.clearUndo()
                        m.preConfirmed = false
                        m.draft = d
                        m.rerenderDraft()
                    }
                    gate.sem.wait()
                    return gate.answer
                }
            }
            do {
                let r = try stitcher.run()
                await MainActor.run {
                    let m = AppModel.shared
                    guard m.runFlag === flag, !flag.isSet else { return }
                    m.runFlag = nil
                    m.elapsed = Date().timeIntervalSince(start) - waits.seconds
                    m.angle = 0; m.straighten = false; m.resetHorizon()
                    m.endPre()
                    m.result = r
                    m.cropMode = .auto
                    m.clearLockedSides(); m.crop = r.autoCrop
                    m.cropTransparent = false
                    // 只改色彩设置的重新合成：几何没变，把旋转与地平线校正恢复回去（先曲线后旋转，裁剪随之重新求解）
                    if !keepHorizon.isIdentity { m.horizon = keepHorizon; m.commitHorizon() }
                    if keepAngle != 0 { m.setAngle(keepAngle, ending: true) }
                    m.phase = .done; m.progress = 1
                    m.skippedAlert = r.skipped
                    m.zoom = 1
                    m.detail = .result
                }
            } catch {
                if flag.isSet { return }
                await MainActor.run {
                    let m = AppModel.shared
                    guard m.runFlag === flag else { return }
                    m.runFlag = nil
                    m.endPre()
                    m.phase = .failed
                    m.stage = error.localizedDescription
                    m.log.append("❌ \(error.localizedDescription)")
                }
            }
        }
    }

    /// 立即停止合成：界面马上恢复，后台在下一个阶段检查点退出，结果丢弃
    func cancelRun() {
        guard phase == .running else { return }
        runFlag?.set()
        runFlag = nil
        answerForce(false)   // 正在等确认时一并放行后台线程
        answerAdjust(nil)
        phase = .idle; progress = 0; stage = ""
        log.append(L10n.t("⏹ 已停止", "⏹ Stopped"))
        sharedCIContext.clearCaches()
    }

    /// Esc：合成中停止合成，导出中停止导出，否则清空照片
    func escape() {
        if phase == .running { cancelRun() }
        else if exporting { cancelExport() }
        else if !files.isEmpty { clear() }
    }

    // MARK: 裁剪

    /// 拖旋转手柄期间冻结的画面框尺寸（拖动开始时的），期间预览不随角度重新缩放
    var lockedFrame: (w: Int, h: Int)?

    /// 预览实际使用的画面框：松手后的过渡动画期间用插值，拖手柄期间用冻结值，其余时候是当前角度下的外接框
    func displayFrame(_ r: StitchResult) -> (w: Double, h: Double) {
        if let a = frameAnim { return a }
        let f = lockedFrame ?? r.frameSize(angle: angle)
        return (Double(f.w), Double(f.h))
    }

    // MARK: 松手后的过渡动画
    @Published var frameAnim: (w: Double, h: Double)?
    private var frameTimer: Timer?
    private var transTarget: IRect?
    /// 预览区尺寸（由 PreviewPane 报告），用来在动画中按同样的规则算缩放
    var previewViewport: CGSize = .zero
    static let previewPad: Double = 24

    private func fitScale(_ w: Double, _ h: Double) -> Double {
        min(max(1, Double(previewViewport.width) - 2 * Self.previewPad) / w,
            max(1, Double(previewViewport.height) - 2 * Self.previewPad) / h)
    }

    /// 画面框与裁剪框从「拖动时的样子」平滑过渡到「求解后的样子」。
    /// 在以画面中心为原点的屏幕坐标里插值裁剪框，画面框尺寸同时插值，预览缩放随之连续变化。
    private func startFrameTransition(oldF: (w: Int, h: Int), newF: (w: Int, h: Int), cropOld: IRect, cropNew: IRect) {
        finishFrameTransition()
        transTarget = cropNew
        crop = cropOld
        frameAnim = (Double(oldF.w), Double(oldF.h))
        let sOld = fitScale(Double(oldF.w), Double(oldF.h)), sNew = fitScale(Double(newF.w), Double(newF.h))
        func rel(_ c: IRect, _ f: (w: Int, h: Int), _ s: Double) -> [Double] {
            [(Double(c.x0) - Double(f.w) / 2) * s, (Double(c.y0) - Double(f.h) / 2) * s,
             (Double(c.x1) - Double(f.w) / 2) * s, (Double(c.y1) - Double(f.h) / 2) * s]
        }
        let A = rel(cropOld, oldF, sOld), B = rel(cropNew, newF, sNew)
        let t0 = CACurrentMediaTime(), duration = 0.28
        frameTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                let p = min((CACurrentMediaTime() - t0) / duration, 1)
                if p >= 1 { self.finishFrameTransition(); return }
                let e = 1 - pow(1 - p, 3)
                let fw = Double(oldF.w) + Double(newF.w - oldF.w) * e
                let fh = Double(oldF.h) + Double(newF.h - oldF.h) * e
                let s = self.fitScale(fw, fh)
                let c = (0..<4).map { A[$0] + (B[$0] - A[$0]) * e }
                self.frameAnim = (fw, fh)
                self.crop = IRect(x0: Int((c[0] / s + fw / 2).rounded()), y0: Int((c[1] / s + fh / 2).rounded()),
                                  x1: Int((c[2] / s + fw / 2).rounded()), y1: Int((c[3] / s + fh / 2).rounded()))
            }
        }
    }

    /// 立即结束过渡，落到最终的裁剪框与画面框
    func finishFrameTransition() {
        frameTimer?.invalidate(); frameTimer = nil
        guard let c = transTarget else { return }
        transTarget = nil
        crop = c
        lockedFrame = nil
        frameAnim = nil
        updateTransparencyInBackground()      // 动画全部结束后才检测，结果出来再显示
    }

    private var transparencyToken = 0
    /// 在后台线程检测给定裁剪框（默认当前的）在当前角度下是否含透明区域；算完且期间没有新的检测请求才写回
    func updateTransparencyInBackground(for c: IRect? = nil) {
        guard let r = result else { return }
        let c = c ?? crop, a = angle
        transparencyToken += 1
        let token = transparencyToken
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let t = r.cropHasTransparency(c, angle: a)
            DispatchQueue.main.async {
                guard let self, self.transparencyToken == token, self.transTarget == nil else { return }
                self.cropTransparent = t
            }
        }
    }

    private func applyCropMode() {
        guard let r = result else { return }
        let f = r.frameSize(angle: angle)
        switch cropMode {
        case .auto: clearLockedSides(); crop = r.optimalCrop(angle: angle) ?? IRect(x0: 0, y0: 0, x1: f.w, y1: f.h)
        case .manual: clearLockedSides()
        }
        updateTransparency()
    }

    func updateTransparency() {
        guard transTarget == nil else { return }   // 过渡动画期间（裁剪框还在变）不检测，结束后由 finishFrameTransition 统一检测
        cropTransparent = result?.cropHasTransparency(crop, angle: angle) ?? false
    }

    /// 设置旋转校正角（度）。画布旋转后，裁剪随模式实时更新：
    /// 边界自适应 → 重新求最优边界；手动 → 裁剪框相对画布中心保持不动。
    /// ending 为拖动结束时的最后一次调用，补做透明区域判断。
    func setAngle(_ value: Double, ending: Bool = false) {
        guard let r = result else { return }
        var a = min(max(value, -Self.maxAngle), Self.maxAngle)
        a = (a * 100).rounded() / 100
        if abs(a) < 0.005 { a = 0 }
        guard a != angle || ending else { return }
        // 拖动手柄的过程中：画布旋转，但预览的画面框（尺寸 / 缩放）与裁剪框都保持不动，
        // 屏幕上裁剪框的位置和大小不变；松手后才按模式重新求裁剪（见 resolveCrop）
        let dragging = angleDragging && !ending
        if a != angle {
            if dragging {
                if lockedFrame == nil { lockedFrame = r.frameSize(angle: angle) }   // 必须在改 angle 之前记下
                angle = a
                angleCropStale = true
            } else {
                let old = r.frameSize(angle: angle)
                angle = a
                resolveCrop(r, angle: a, old: old, new: r.frameSize(angle: a))
            }
        }
        if ending && angleCropStale {
            angleCropStale = false
            let f = r.frameSize(angle: angle)
            let old = lockedFrame ?? f          // 裁剪框此刻仍在拖动开始时的画面框坐标里
            let cropOld = crop
            resolveCrop(r, angle: angle, old: old, new: f)
            if previewViewport.width > 0, old != f || crop != cropOld {
                // 松手：先把旧的提示清掉（过渡动画期间不显示、不检测），动画全部结束后再检测并显示
                transparencyToken += 1
                cropTransparent = false
                startFrameTransition(oldF: old, newF: f, cropOld: cropOld, cropNew: crop)
                return
            }
            lockedFrame = nil
        }
        // 边界自适应模式下裁剪本就在不透明区域内，拖动过程中不必判断
        if !dragging && (cropMode != .auto || ending) { updateTransparency() }   // 拖动 / 过渡过程中不检测透明区域
    }

    /// 画布旋转后按当前模式求裁剪：
    /// 边界自适应 → 重新求最优边界；手动 → 裁剪框相对画布中心保持不动。
    private func resolveCrop(_ r: StitchResult, angle a: Double, old: (w: Int, h: Int), new f: (w: Int, h: Int)) {
        switch cropMode {
        case .auto:
            let ls = lockedSides
            if ls.l || ls.r || ls.t || ls.b {
                // 锁住的边随画面中心平移后固定，其余边重新求最优；放不下就解锁，退回完全自适应
                let c = crop, dx = (f.w - old.w) / 2, dy = (f.h - old.h) / 2
                var pins = CropPins()
                if ls.l { pins.left = min(max(c.x0 + dx, 0), f.w) }
                if ls.r { pins.right = min(max(c.x1 + dx, 0), f.w) }
                if ls.t { pins.top = min(max(c.y0 + dy, 0), f.h) }
                if ls.b { pins.bottom = min(max(c.y1 + dy, 0), f.h) }
                let start = IRect(x0: pins.left ?? c.x0 + dx, y0: pins.top ?? c.y0 + dy,
                                  x1: pins.right ?? c.x1 + dx, y1: pins.bottom ?? c.y1 + dy)
                if let n = r.optimalCrop(angle: a, pins: pins, start: start, minSize: Self.minCropSize(f)) { crop = n; return }
                clearLockedSides()
            }
            crop = r.optimalCrop(angle: a) ?? IRect(x0: 0, y0: 0, x1: f.w, y1: f.h)
        case .manual:
            let c = crop
            let x0 = min(max(c.x0 + (f.w - old.w) / 2, 0), max(f.w - c.w, 0))
            let y0 = min(max(c.y0 + (f.h - old.h) / 2, 0), max(f.h - c.h, 0))
            crop = IRect(x0: x0, y0: y0, x1: min(x0 + c.w, f.w), y1: min(y0 + c.h, f.h))
        }
    }

    /// 拖动裁剪框；dx, dy 为输出画面像素位移。
    /// 「边界自适应」模式下被拖动的边只能在不透明区域内移动，其余边在不透明区域内自动取最优；
    /// 手动模式按拖动的位置直接调整。
    func dragCrop(_ h: CropHandle, dx: Double, dy: Double) {
        guard let r = result else { return }
        if dragStart == nil { dragStart = crop; dragging = true }
        let s = dragStart!
        let f = r.frameSize(angle: angle)
        let W = Double(f.w), H = Double(f.h)
        let minSize = Double(Self.minCropSize(f))
        var x0 = Double(s.x0), y0 = Double(s.y0), x1 = Double(s.x1), y1 = Double(s.y1)
        let (left, right, top, bottom) = h.sides
        dragSides = h.sides
        dragIsMove = (h == .move)

        if cropMode == .auto {
            // 只固定正在拖的边，其余边在不透明区域内重新求最优
            var pins = CropPins()
            if left { pins.left = Int((x0 + dx).rounded()) }
            if right { pins.right = Int((x1 + dx).rounded()) }
            if top { pins.top = Int((y0 + dy).rounded()) }
            if bottom { pins.bottom = Int((y1 + dy).rounded()) }
            if h != .move {   // 之前锁住的边保持不动
                if lockedSides.l && !left { pins.left = s.x0 }
                if lockedSides.r && !right { pins.right = s.x1 }
                if lockedSides.t && !top { pins.top = s.y0 }
                if lockedSides.b && !bottom { pins.bottom = s.y1 }
            }
            if !pins.isEmpty, let c = r.optimalCrop(angle: angle, pins: pins, start: s, minSize: Self.minCropSize(f)) {
                crop = c
            }
            return
        }

        switch h {
        case .move:
            let w = x1 - x0, hh = y1 - y0
            x0 = min(max(x0 + dx, 0), W - w); y0 = min(max(y0 + dy, 0), H - hh)
            x1 = x0 + w; y1 = y0 + hh
        default:
            if left { x0 = min(max(x0 + dx, 0), x1 - minSize) }
            if right { x1 = max(min(x1 + dx, W), x0 + minSize) }
            if top { y0 = min(max(y0 + dy, 0), y1 - minSize) }
            if bottom { y1 = max(min(y1 + dy, H), y0 + minSize) }
        }
        crop = IRect(x0: Int(x0.rounded()), y0: Int(y0.rounded()), x1: Int(x1.rounded()), y1: Int(y1.rounded()))
    }

    /// 边界自适应下双击一条边（或角）：只把这条边推向不透明区域的边界（放不下就停在能到的最远处），
    /// 其余的边保持原位、不自适应。
    /// 角牵动两条边：两条边同时推会按同一比例一起停在半路，所以逐条推——先推的一条到最远，
    /// 后推的一条在它的基础上到最远；两种先后顺序都试，取面积大的。
    func snapToBoundary(_ h: CropHandle) {
        guard cropMode == .auto, let r = result else { return }
        let f = r.frameSize(angle: angle), c = crop
        let (left, right, top, bottom) = h.sides
        let ms = Self.minCropSize(f)
        if left { lockedSides.l = false }; if right { lockedSides.r = false }
        if top { lockedSides.t = false }; if bottom { lockedSides.b = false }

        /// 在 from 的基础上只推一条边（其余三边固定在 from 的位置）
        func push(_ side: CropHandle, from: IRect) -> IRect? {
            var pins = CropPins(left: from.x0, right: from.x1, top: from.y0, bottom: from.y1)
            switch side {
            case .left: pins.left = 0
            case .right: pins.right = f.w
            case .top: pins.top = 0
            default: pins.bottom = f.h
            }
            return r.optimalCrop(angle: angle, pins: pins, start: from, minSize: ms)
        }
        var edges: [CropHandle] = []
        if left { edges.append(.left) }
        if right { edges.append(.right) }
        if top { edges.append(.top) }
        if bottom { edges.append(.bottom) }

        func run(_ order: [CropHandle]) -> IRect? {
            var cur = c
            for e in order { guard let n = push(e, from: cur) else { return nil }; cur = n }
            return cur
        }
        let candidates = [run(edges), edges.count == 2 ? run(edges.reversed()) : nil].compactMap { $0 }
        guard let n = candidates.max(by: { $0.w * $0.h < $1.w * $1.h }) else { return }
        crop = n
        updateTransparency()
    }

    func endDrag() {
        if cropMode == .auto && dragging && !dragIsMove {   // 刚拖过的边锁住
            lockedSides = (lockedSides.l || dragSides.l, lockedSides.r || dragSides.r,
                           lockedSides.t || dragSides.t, lockedSides.b || dragSides.b)
        }
        dragSides = (false, false, false, false)
        dragStart = nil; dragging = false
        updateTransparency()
    }

    // MARK: 导出

    /// 导出可随时停止：后台线程通过它查询是否已取消
    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
        func set() { lock.lock(); v = true; lock.unlock() }
    }
    private var exportFlag: CancelFlag?
    private var runFlag: CancelFlag?

    func export() {
        guard let r = result, !exporting else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.uti]
        panel.nameFieldStringValue = r.defaultExportName(format)
        panel.directoryURL = exportDirectory(source: r.sourceURL)
        panel.canCreateDirectories = true
        panel.message = cropTransparent
            ? (format == .heic
                ? L10n.t("裁剪框包含透明区域，将导出带透明通道的 HEIC", "Crop includes transparent areas; exporting HEIC with alpha channel")
                : L10n.t("JPEG 不支持透明，透明区域将为黑色", "JPEG does not support transparency; transparent areas will be black"))
            : L10n.t("导出 \(format.rawValue)（保留 HDR 与元数据）", "Export \(format.rawValue) (preserves HDR and metadata)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true; exportError = nil
        let flag = CancelFlag()
        exportFlag = flag
        let c = crop, ang = angle, ten = tenBit, q = quality, f = format
        // 先写到同目录的临时文件，完成后再换到目标位置：中途停止不会留下残缺文件，也不会覆盖原有文件
        let tmp = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).partial")
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            do {
                try r.export(crop: c, angle: ang, to: tmp, format: f, tenBit: ten, quality: q, isCancelled: { flag.isSet })
                // 编码器的最后一步无法中断；若这期间已停止，结果直接丢弃
                if flag.isSet { try? fm.removeItem(at: tmp); return }
                if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: tmp) } else { try fm.moveItem(at: tmp, to: url) }
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
                await MainActor.run {
                    let m = AppModel.shared
                    guard m.exportFlag === flag else { return }
                    m.exporting = false; m.lastExport = url; m.lastExportSize = size; m.exportFlag = nil
                }
            } catch {
                try? fm.removeItem(at: tmp)
                if flag.isSet { return }
                await MainActor.run {
                    let m = AppModel.shared
                    guard m.exportFlag === flag else { return }
                    m.exporting = false; m.exportError = error.localizedDescription; m.exportFlag = nil
                }
            }
        }
    }

    /// 立即停止导出：界面马上恢复，后台在下一个检查点退出（或完成后丢弃结果）
    func cancelExport() {
        exportFlag?.set()
        exportFlag = nil
        exporting = false
    }

    func revealExport() {
        if let u = lastExport { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }
}

