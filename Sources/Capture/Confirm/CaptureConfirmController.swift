import AppKit
import OSLog
import SwiftUI

/// 用户在确认台上的收尾动作，决定保存链怎么落地（见 CaptureOrchestrator.galleryApplyAndSave）。
enum ConfirmDisposition: Equatable {
    /// 保存到用户文件夹（是否同时复制由「保存后复制」偏好决定）。
    case save
    /// 只复制到剪贴板：成品留在 Rune 库内，用户文件夹零写入。
    case copyOnly
    /// 复制到剪贴板 + 保存到用户文件夹。
    case copyAndSave
}

/// 截图确认模式控制器：截图后不落盘，冻结显示 + 底部工具栏，用户确认才保存。
///
/// 交互（docs/交互设计.md · 截图确认模式）：
/// - 全屏画布（不激活应用的面板 CanvasPanel）显示刚截的图（屏幕冻结感）
/// - 屏幕底部居中浮起红白工具栏（标注/复制/贴图/取消/保存）
/// - Enter=回车默认动作（出厂仅复制）、⇧⌘Enter=复制并保存、⌘S=保存、
///   Esc=取消（零残留：不写文件、不建历史）
/// - 「仅复制」也会进 Rune 历史，成品留在库内，用户文件夹零写入
@MainActor
final class CaptureConfirmController: NSObject {
    static let shared = CaptureConfirmController()
    private static let transitionLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.tc.rune",
        category: "ScrollCaptureTransition"
    )

    private var canvasWindow: CanvasPanel?
    private var toolbarPanel: NSPanel?
    private var continuation: CheckedContinuation<[AnnotationItem]?, Never>?
    private var targetScreen: NSScreen?
    /// 原始选区（CG 全局点坐标）——「滚动长图」用它重启滚动截图
    private var capturedRegion: CGRect?
    private var capturedSource: CaptureSource?
    /// 选区原图与整屏定格帧：工具栏面板按背后画面亮度切外观时取样用
    private var captureImage: CGImage?
    private var freezeImage: CGImage?
    /// 焦点守护：点完工具栏按钮后把键盘焦点还给画布（否则 Enter/Esc 失灵）
    private var focusMonitor: Any?

    /// 选区被拖动/缩放后的工具栏锚点（全局 AppKit 坐标）。
    /// nil = 用原始截图选区锚定（默认行为）。
    private var toolbarAnchorOverride: CGRect?

    /// 用户自己把工具条拖到哪儿了（AppKit 全局坐标）。
    /// nil = 仍按选区自动定位。
    private var toolbarUserOrigin: NSPoint?
    /// 拖拽过程中的起点（面板原点 + 鼠标按下位置）
    private var toolbarDragStartOrigin: NSPoint = .zero
    private var toolbarDragStartMouse: NSPoint = .zero

    /// 画布视图（弱引用供工具栏驱动）
    private(set) weak var canvas: ConfirmCanvasView?

    private override init() { super.init() }

    /// 工具条最左侧「把手」的可拖动宽度（点）。
    /// 把手就画在这一小片上，命中区和视觉完全对齐。
    static let toolbarGripWidth: CGFloat = 26

    // MARK: - 入口

    /// 进入确认模式。
    /// - Parameters:
    ///   - image: 截好的图（CGImage）
    ///   - screen: 截图所在屏（工具栏贴这个屏的底部）
    /// - Returns: 用户确认时返回标注列表（可为空数组=不带标注保存）；取消返回 nil
    func present(
        image: CGImage,
        on screen: NSScreen?,
        region: CGRect? = nil,
        backgroundImage: CGImage? = nil,
        source: CaptureSource? = nil
    ) async -> [AnnotationItem]? {
        // 防重入：已有确认会话时直接取消新的
        guard continuation == nil else { return nil }

        // 每次确认会话从干净的转场状态开始，避免上一次异常中断留下陈旧意图。
        pendingScrollRequested = false
        pendingScrollRegion = nil
        pendingScrollSource = nil
        pendingBurstRequested = false
        pendingBurstRegion = nil
        confirmedImage = nil
        disposition = .save

        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first!
        capturedRegion = region
        capturedSource = source
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if !arguments.contains("--audit-confirm") || arguments.contains("--audit-confirm-text") {
            installFocusGuard()
        }
        #else
        installFocusGuard()
        #endif

        return await withCheckedContinuation { cont in
            self.continuation = cont
            self.showWindows(
                image: image,
                backgroundImage: backgroundImage,
                on: targetScreen
            )
        }
    }

    // MARK: - 窗口搭建

    private func showWindows(
        image: CGImage,
        backgroundImage: CGImage?,
        on screen: NSScreen
    ) {
        targetScreen = screen
        captureImage = image
        freezeImage = backgroundImage
        toolbarAnchorOverride = nil
        let canvas = ConfirmCanvasView(
            image: image,
            backgroundImage: backgroundImage,
            capturedRegion: capturedRegion,
            screen: screen,
            controller: self
        )
        let window = CanvasPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.becomesKeyOnlyIfNeeded = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenPrimary]
        window.contentView = canvas
        window.makeKeyAndOrderFront(nil)
        Self.transitionLogger.notice(
            "Confirm stage shown key=\(window.isKeyWindow, privacy: .public)"
        )

        canvasWindow = window
        self.canvas = canvas

        #if DEBUG
        // 第一次拖拽回归：保持画布为 key window，并预选打码工具，供真实鼠标验证。
        if ProcessInfo.processInfo.arguments.contains("--audit-confirm-first-redaction") {
            canvas.selectedTool = .blur
            canvas.refreshCursor()
        }
        #endif

        // 底部工具栏（同 BurstStatusBar 的 NSPanel 配方，改贴屏幕底部）
        let toolbar = ConfirmToolbarView(controller: self)
        let panel = ToolbarPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 120, height: RuneTheme.barHeight)),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) + 1)
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: toolbar)

        // 工具条可拖动（飞书同款：最左边一个把手，拖着走）。
        // 整屏截图时工具条只能塞在屏幕左下角、正压着画面，挪不动很碍事。
        let pan = NSPanGestureRecognizer(target: self, action: #selector(handleToolbarPan(_:)))
        pan.delegate = self
        panel.contentView?.addGestureRecognizer(pan)

        toolbarPanel = panel
        layoutToolbarInitial()
        panel.orderFrontRegardless()

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--audit-confirm")
            || ProcessInfo.processInfo.arguments.contains("--audit-confirm-text")
            || ProcessInfo.processInfo.arguments.contains("--audit-confirm-scroll-e2e") {
            panel.makeKeyAndOrderFront(nil)
        }
        #endif

        // 这里刻意不 `NSApp.activate`：画布是不激活应用的面板，照样收键盘
        // （快捷键、回车、Esc 都在画布的 keyDown 里）。Rune 不抢前台，用户在
        // 原应用里开着的下拉菜单、浮窗就还活着——点「长图」才有活的窗口可滚。
        // 以前一进确认台就抢前台：菜单在框选那一步就被收掉，确认台上盖着的
        // 定格图一撤，看起来就是"一点长图窗口就没了"。
        // 真正需要前台应用身份的操作（打字输入法、把图拖去别的应用）各自
        // 在开始那一刻再激活，见 ConfirmCanvasView.activateForEditing()。
    }

    // MARK: - 工具栏布局

    /// SwiftUI 量好的真实内容宽度上报：面板直接照抄（瞬时定位，不走动画——
    /// 动画过渡帧面板比内容窄，会把按钮压扁）。
    func toolbarSizeChanged(_ size: CGSize) {
        guard toolbarPanel != nil, size.width > 50, size.height > 30 else { return }
        applyToolbarSize(CGSize(width: ceil(size.width), height: ceil(size.height)))
    }

    /// 初始尽力 sizing（onAppear 的宽度上报随后会立刻校正）。
    private func layoutToolbarInitial() {
        guard let hosting = toolbarPanel?.contentView as? NSHostingView<ConfirmToolbarView> else { return }
        let fitSize = hosting.fittingSize
        guard fitSize.width > 50, fitSize.width < 4000, fitSize.height > 30 else { return }
        applyToolbarSize(CGSize(width: ceil(fitSize.width), height: ceil(fitSize.height)))
    }

    private func applyToolbarSize(_ size: CGSize) {
        guard let panel = toolbarPanel else { return }
        let sf = targetScreen?.visibleFrame ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // 屏幕太窄时装不下就缩到屏幕内（保留最小边距 16）
        let finalWidth = min(size.width, sf.width - 32)
        let finalHeight = min(size.height, sf.height - 24)
        let captureFrame = toolbarAnchorOverride ?? capturedRegion.flatMap { appKitFrame(for: $0) }
        let x: CGFloat
        let y: CGFloat
        if let userOrigin = toolbarUserOrigin {
            // 用户自己拖过位置：保留他放的地方，只更新尺寸。
            // （整屏截图时自动定位只能塞到屏幕左下角、压着画面，挪不动很碍事。）
            let clamped = clampToScreen(origin: userOrigin, size: CGSize(width: finalWidth, height: finalHeight), in: sf)
            x = clamped.x
            y = clamped.y
        } else {
            x = min(
                max((captureFrame?.midX ?? sf.midX) - finalWidth / 2, sf.minX + 16),
                sf.maxX - finalWidth - 16
            )
            y = {
                guard let captureFrame else { return sf.minY + 20 }
                let below = captureFrame.minY - finalHeight - 14
                if below >= sf.minY + 12 { return below }
                let above = captureFrame.maxY + 14
                if above + finalHeight <= sf.maxY - 12 { return above }
                return sf.minY + 20
            }()
        }
        let newFrame = NSRect(
            x: x,
            y: y,
            width: finalWidth,
            height: finalHeight
        )
        // 任一分量（宽/高/横/纵）没到位就重设。注意不能用 &&
        // ——面板装 contentView 时会自动变到内容宽度但停在原点，
        // 只比宽度会误判"已就位"，工具栏就永远留在左下角。
        let f = panel.frame
        let needsMove = abs(newFrame.width - f.width) > 0.5
            || abs(newFrame.height - f.height) > 0.5
            || abs(newFrame.minX - f.minX) > 0.5
            || abs(newFrame.minY - f.minY) > 0.5
        if needsMove {
            panel.setFrame(newFrame, display: true)
        }
        updateToolbarAppearance(for: newFrame)
    }

    /// 把工具条落点夹在屏幕内（留 16 边距，别拖到屏幕外找不着）。
    private func clampToScreen(origin: NSPoint, size: CGSize, in screen: NSRect) -> NSPoint {
        NSPoint(
            x: min(max(origin.x, screen.minX + 16), max(screen.minX + 16, screen.maxX - size.width - 16)),
            y: min(max(origin.y, screen.minY + 12), max(screen.minY + 12, screen.maxY - size.height - 12))
        )
    }

    /// 拖动工具条：只认最左边把手那一小片（见 gestureRecognizerShouldBegin）。
    ///
    /// 关键：用 **全局** 鼠标位置（NSEvent.mouseLocation），不能用手势的
    /// `location(in: nil)`——那是窗口自身坐标系，窗口正跟着鼠标动，
    /// 拿它算差值会形成反馈回路，面板只走一半距离。
    @objc private func handleToolbarPan(_ gesture: NSPanGestureRecognizer) {
        guard let panel = toolbarPanel else { return }
        switch gesture.state {
        case .began:
            toolbarDragStartOrigin = panel.frame.origin
            toolbarDragStartMouse = NSEvent.mouseLocation
        case .changed:
            let mouse = NSEvent.mouseLocation
            let origin = NSPoint(
                x: toolbarDragStartOrigin.x + (mouse.x - toolbarDragStartMouse.x),
                y: toolbarDragStartOrigin.y + (mouse.y - toolbarDragStartMouse.y)
            )
            let screen = targetScreen?.visibleFrame ?? NSScreen.main?.visibleFrame
                ?? NSScreen.screens.first?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let clamped = clampToScreen(origin: origin, size: panel.frame.size, in: screen)
            panel.setFrameOrigin(clamped)
            toolbarUserOrigin = clamped
        default:
            break
        }
    }

    /// 悬浮条底是 Liquid Glass：亮度跟随背后画面，文字颜色跟随窗口外观。
    /// 采样工具栏背后的真实画面亮度，切 aqua/darkAqua 让底色和文字同步——
    /// 否则深色截图底上玻璃变黑、黑字不可见。
    private func updateToolbarAppearance(for frame: NSRect) {
        guard let panel = toolbarPanel,
              let screen = targetScreen,
              let canvas,
              let captureImage else { return }
        let local = frame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        guard let luminance = ToolbarBackdropAppearance.compositeLuminance(
            toolbarRect: local,
            selectionRect: canvas.imageDrawRect,
            captureImage: captureImage,
            freezeImage: freezeImage,
            canvasBounds: canvas.bounds
        ) else { return }
        let name = ToolbarBackdropAppearance.appearanceName(forLuminance: luminance)
        if panel.effectiveAppearance.name != name {
            panel.appearance = NSAppearance(named: name)
        }
    }

    /// SCK 的选区坐标是“主屏左上为原点”，面板位置使用 AppKit 的“左下为原点”。
    private func appKitFrame(for region: CGRect) -> CGRect? {
        guard let screen = targetScreen else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        return CGRect(
            x: region.minX,
            y: primaryHeight - region.maxY,
            width: region.width,
            height: region.height
        )
    }

    // MARK: - 结束

    /// 确认画布选区调整后的成图（nil = 未调整）。编排器保存时优先用它；
    /// 每次确认会话开始时清空。
    private(set) var confirmedImage: CGImage?

    /// 用户点保存/按 Enter（保存类动作）。
    func confirm() {
        disposition = .save
        canvas?.finishTextEditing()
        confirmedImage = canvas?.croppedImage()
        finish(result: canvas?.remappedAnnotations() ?? [])
    }

    /// 本次确认的收尾动作。每次开场在 present() 复位为 .save，
    /// 保存链消费它决定"要不要写用户文件夹"。读后不复位——下一次会话自己会重置。
    private(set) var disposition: ConfirmDisposition = .save

    /// 回车默认动作：跟随「回车默认动作」设置，出厂为仅复制。
    func confirmWithPreferredAction() {
        switch AppPreferences.confirmReturnAction {
        case .copyOnly: copyOnlyAndConfirm()
        case .copyAndSave: copyAndConfirm()
        case .save: confirm()
        }
    }

    /// 仅复制：进剪贴板 + Rune 历史，但不写用户文件夹。
    func copyOnlyAndConfirm() {
        disposition = .copyOnly
        canvas?.finishTextEditing()
        canvas?.copyImageToPasteboard()
        confirmedImage = canvas?.croppedImage()
        finish(result: canvas?.remappedAnnotations() ?? [])
    }

    /// 复制并保存：剪贴板 + 用户文件夹。
    func copyAndConfirm() {
        disposition = .copyAndSave
        canvas?.finishTextEditing()
        canvas?.copyImageToPasteboard()
        confirmedImage = canvas?.croppedImage()
        finish(result: canvas?.remappedAnnotations() ?? [])
    }

    /// 用户点取消/按 Esc。零残留。
    func cancel() {
        finish(result: nil)
    }

    /// 「滚动长图」：结束当前确认（不保存），让编排器以当前选区重启滚动截图。
    /// requested 与 region 分开记录：即使某些入口没有原始选区，也必须继续打开
    /// 长图框选，不能因为 region=nil 就把一次真实点击吞掉。
    private(set) var pendingScrollRequested = false
    private(set) var pendingScrollRegion: CGRect?
    private(set) var pendingScrollSource: CaptureSource?
    func requestScrollCapture() {
        pendingScrollRequested = true
        pendingScrollRegion = capturedRegion
        pendingScrollSource = capturedSource
        Self.transitionLogger.notice(
            "Long-image button requested transition regionPresent=\(self.capturedRegion != nil, privacy: .public) targetPID=\(self.capturedSource?.processID ?? -1, privacy: .public)"
        )
        finish(result: nil)
    }

    /// 「连拍」：结束当前确认（不保存），编排器以当前选区开始连续拍摄。
    private(set) var pendingBurstRequested = false
    private(set) var pendingBurstRegion: CGRect?
    func requestBurstCapture() {
        pendingBurstRequested = true
        pendingBurstRegion = capturedRegion
        finish(result: nil)
    }

    func clearPendingBurst() {
        pendingBurstRequested = false
        pendingBurstRegion = nil
    }

    /// 编排器消费转滚动意图后清空。
    func clearPendingScroll() {
        pendingScrollRequested = false
        pendingScrollRegion = nil
        pendingScrollSource = nil
    }

    private func finish(result: [AnnotationItem]?) {
        closeWindows()
        let cont = continuation
        continuation = nil
        cont?.resume(returning: result)
    }

    /// 确认画布选区移动/缩放时由画布调用：工具栏跟随新选区重新落位。
    /// 位置规则不变——优先选区下方，放不下换上方，再不行回屏幕底部。
    func relayoutToolbar(near anchor: CGRect) {
        guard let panel = toolbarPanel else { return }
        toolbarAnchorOverride = anchor
        applyToolbarSize(panel.frame.size)
    }

    /// 每次鼠标抬起：若画布窗丢了 key（被工具栏按钮点击影响）就立刻拿回来。
    private func installFocusGuard() {
        removeFocusGuard()
        focusMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            Task { @MainActor in
                guard let self, let win = self.canvasWindow, win.isVisible else { return }
                if !win.isKeyWindow {
                    NSLog("RUNEFOCUS 画布丢 key，抢回")
                    win.makeKeyAndOrderFront(nil)
                }

                // 文字工具会在画布上嵌入 NSTextField。它编辑时，窗口的
                // firstResponder 实际是系统 field editor（NSTextView），不是输入框本身。
                // 这时不能把焦点抢回画布，否则输入框可见但收不到键盘内容。
                if self.canvas?.isEditingText == true,
                   win.firstResponder is NSTextView {
                    return
                }

                // 键盘焦点兜底：first responder 不是画布就重设
                if !(win.firstResponder is ConfirmCanvasView) {
                    NSLog("RUNEFOCUS firstResponder=\(String(describing: win.firstResponder)) 重设画布")
                    win.makeFirstResponder(self.canvas)
                }
            }
            return event
        }
    }

    private func removeFocusGuard() {
        if let focusMonitor {
            NSEvent.removeMonitor(focusMonitor)
        }
        focusMonitor = nil
    }

    private func closeWindows() {
        removeFocusGuard()
        canvas?.cancelContentAnalysis()
        toolbarPanel?.orderOut(nil)
        toolbarPanel = nil
        canvasWindow?.orderOut(nil)
        canvasWindow = nil
        canvas = nil
        captureImage = nil
        freezeImage = nil
        capturedSource = nil
        targetScreen = nil
        toolbarUserOrigin = nil
    }
}

// MARK: - 工具条拖动

extension CaptureConfirmController: NSGestureRecognizerDelegate {
    /// 只有把手那一小片能拖动工具条；别的地方（按钮、颜色块）还是正常点击。
    func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? NSPanGestureRecognizer,
              let view = pan.view else { return false }
        let location = pan.location(in: view)
        return location.x <= Self.toolbarGripWidth
    }
}

// MARK: - 窗口子类

/// 全屏画布：不激活应用的面板（同选区浮层 OverlayPanel 的配方）。
/// 能成为 key 收键盘，但不会把 Rune 顶成前台应用。
private final class CanvasPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cursorUpdate(with event: NSEvent) {}
}

/// 底部工具栏面板：nonactivating 不抢画布焦点；点击按钮仍可触发（SwiftUI 按钮）。
private final class ToolbarPanel: NSPanel {
    override var canBecomeKey: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--audit-confirm")
            || ProcessInfo.processInfo.arguments.contains("--audit-confirm-text")
            || ProcessInfo.processInfo.arguments.contains("--audit-confirm-scroll-e2e") {
            return true
        }
        #endif
        return false
    }
}
