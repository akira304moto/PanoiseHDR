// 运行 Tools/verify-preview.sh；不打开应用窗口。
import AppKit
import SwiftUI

@main struct PreviewCheck {
    @MainActor static func main() {
        let model = AppModel()
        model.cropMode = .manual     // 「不透明边界」下拖边会被约束在不透明区域内；这里检验的是自由拖动
        let width = 600, height = 400
        model.result = StitchResult(width: width, height: height,
            sdr: Array(repeating: Array(repeating: 20000, count: width * height), count: 3),
            hdr: nil, mask: Array(repeating: 255, count: width * height), properties: [:],
            sourceURL: URL(fileURLWithPath: "/tmp/preview-test"))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        scroll.allowsMagnification = true
        scroll.minMagnification = 1; scroll.maxMagnification = 4
        let document = PreviewDocumentView(model: model, scale: 0.5, content: AnyView(Color.clear))
        document.frame = CGRect(x: 0, y: 0, width: 348, height: 248)
        document.imageFrame = CGRect(x: 24, y: 24, width: 300, height: 200)
        document.layoutCanvas()
        scroll.documentView = document
        print("Created real AppKit scroll/document/interaction hierarchy"); fflush(stdout)
        let view = document.interaction
        let original = IRect(x0: 100, y0: 100, x1: 500, y1: 300)
        let points = [CGPoint(x: 50, y: 50), CGPoint(x: 250, y: 50),
                      CGPoint(x: 50, y: 150), CGPoint(x: 250, y: 150),
                      CGPoint(x: 50, y: 100), CGPoint(x: 250, y: 100),
                      CGPoint(x: 150, y: 50), CGPoint(x: 150, y: 150)]   // 框内部不再移动裁剪框（拖动平移视野）
        // 无窗口时 NSScrollView 启动实时放大会要求图形会话；先验证滚动入口的命中。
        model.crop = original
        for point in points {
            precondition(scroll.hitTest(view.convert(point, to: scroll.superview)) === view)
        }
        // 角标外 20 点仍可命中（图标本身只延伸 16 点）。
        let enlargedCornerPoint = CGPoint(x: 30, y: 30)
        precondition(scroll.hitTest(view.convert(enlargedCornerPoint, to: scroll.superview)) === view)
        print("PASS: actual scroll/document hit routing and enlarged corner targets"); fflush(stdout)
        // 用原生父视图 bounds 变换验证相同的缩放/坐标转换，不需要启动应用窗口。
        document.removeFromSuperview()
        let parent = NSView(frame: CGRect(x: 0, y: 0, width: 1600, height: 1200))
        parent.addSubview(document)
        for zoom in [1.0, 1.5, 2.0, 4.0] {
            parent.setBoundsSize(CGSize(width: 1600 / zoom, height: 1200 / zoom))
            for (index, point) in points.enumerated() {
                model.crop = original
                // 从父视图入口命中，不直接调用交互子视图的 hitTest。
                let inParent = view.convert(point, to: parent.superview)
                precondition(parent.hitTest(inParent) === view, "hitTest zoom \(zoom) handle \(index)")
                let start = view.convert(point, to: nil)
                let end = view.convert(CGPoint(x: point.x + 10, y: point.y + 5), to: nil)
                precondition(abs((end.x - start.x) - 10 * zoom) < 0.01)
                func event(_ type: NSEvent.EventType, _ location: CGPoint) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                }
                view.mouseDown(with: event(.leftMouseDown, start))
                view.mouseDragged(with: event(.leftMouseDragged, end))
                view.mouseUp(with: event(.leftMouseUp, end))
                let c = model.crop
                precondition(c.x0 == original.x0 + ([0, 2, 4].contains(index) ? 20 : 0))
                precondition(c.x1 == original.x1 + ([1, 3, 5].contains(index) ? 20 : 0))
                precondition(c.y0 == original.y0 + ([0, 1, 6].contains(index) ? 10 : 0))
                precondition(c.y1 == original.y1 + ([2, 3, 7].contains(index) ? 10 : 0))
                precondition(!model.dragging && model.cropMode == .manual)
            }
            print("PASS: native hit routing and 8 crop drags at \(zoom)x"); fflush(stdout)
        }
    }
}
