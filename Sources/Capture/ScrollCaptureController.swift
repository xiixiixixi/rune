import AppKit
import CaptureKit
import CaptureKitSCK
import ImageIO
import OSLog
import SwiftUI
@preconcurrency import Vision

// 滚动配准核心（滚动条列/吸顶行检测、全帧 Vision 配准、
// 逐字节稳定帧、最少新内容行数校验、帧数预算、收尾补帧）移植自 capcap：
// https://github.com/realskyrin/capcap （MIT License, Copyright 2026 realskyrin）。
// 完整许可文本见随源码与安装包提供的 THIRD_PARTY_NOTICES.md。
// 双向拼接、区间跟踪与重复条带闸门为 Rune 自有实现。

enum ScrollCaptureMode: String {
    case automatic
    case manual

    var label: String {
        switch self {
        case .automatic: return "自动"
        case .manual: return "手动"
        }
    }

    var systemImage: String {
        switch self {
        case .automatic: return "arrow.down.to.line.compact"
        case .manual: return "hand.draw"
        }
    }
}

/// 滚动截图（飞书同款）：点「开始滚动」后由 Rune 自动向下滚动页面；
/// 用户一滚滚轮、一挪鼠标，立刻交还控制权改成手动。
///
/// 自动滚动要往系统注入滚轮事件，需要「辅助功能」权限（飞书同样需要：
/// 其 main_window.cc 的 OnAutoScrollButtonClick 先查权限，没有就提示并留在
/// 手动）。没授权时退回手动，但把原因和开通办法写在控制条上，不再静默当手动。
///
/// 拼接遵循钉钉/飞书的通用做法：相邻帧找重叠 → 只追加真正新出现的内容。
/// 支持**双向**：向下滚追加到底部，向上滚（聊天记录补历史）插入顶部；
/// 区间跟踪（ScrollRangeTracker）保证来回滚动绝不重复拼接。
@MainActor
@Observable
final class ScrollCaptureController {
    static let shared = ScrollCaptureController()
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.tc.rune",
        category: "ScrollCapture"
    )

    private(set) var isActive = false
    private var isPreparing = false
    private(set) var capturedFrameCount = 0
    private(set) var stitchedHeight = 0
    private(set) var statusMessage = "请选择要滚动的区域"
    private(set) var mode: ScrollCaptureMode = .manual
    private(set) var isPaused = false
    private(set) var isFinishing = false
    private(set) var isAwaitingStart = false
    private(set) var livePreviewImage: NSImage?

    private let engine = SCKStillCaptureBackend()
    private var captureTask: Task<Void, Never>?
    private var targetRect: CGRect?
    private var targetProcessID: pid_t?
    private var previousImage: CGImage?
    /// 首次确认滚动时锁定的固定栏，只在成片顶部/底部各保留一次。
    private var fixedBandsLocked = false
    private var fixedTopPx = 0
    private var fixedBottomPx = 0
    private var fixedHeaderImage: CGImage?
    private var fixedFooterImage: CGImage?
    private var segments: [CGImage] = []
    /// 已捕获内容区间（首帧顶行为 0）：决定追加底部 / 插入顶部 / 回退不拼。
    private var tracker: ScrollRangeTracker?
    /// 上一次成功匹配的滚动方向：自动模式的先验（手动模式不带先验——
    /// 准周期内容上先验会把"真实位移+周期"的错误解锁进记忆并自我强化）。
    private var lastScrollDirection: ScrollDirection?
    /// 长图头部/尾部最近若干灰度行的采样缓存：重复条带闸门的比对基准。
    private var stitchHeadRows: [[UInt8]] = []
    private var stitchTailRows: [[UInt8]] = []

    // MARK: - 移植自 capcap 的配准前置状态（MIT, github.com/realskyrin/capcap）
    //
    // 滚动条滑块和吸顶导航在两帧间不随内容移动，Vision 会把它们当作证据、
    // 报出一个"折中"的位移（通常远小于真实滚动量）。capcap 的做法是从
    // 首个有运动的帧对里把这两类区域检测出来，之后每帧喂给 Vision 前裁掉。
    private var scrollbarWidthPx = 0
    private var scrollbarDetected = false
    private var stickyHeaderPx = 0
    private var stickyHeaderDetectionDone = false
    private var stickyHeaderSamplesTaken = 0

    private var scaleFactor: CGFloat = 1
    private var displayID: CGDirectDisplayID?
    private var unchangedRounds = 0
    private var mismatchRounds = 0
    private var hasObservedGrowth = false
    /// Snapboard 式到底验证：首次判到底先补一次更长的滚动再确认。
    private var endVerificationAttempted = false
    private var originalCursorLocation: CGPoint?
    private var cursorHiddenOnDisplay: CGDirectDisplayID?
    private var lastCaptureFailureDescription: String?
    private var lastSampledScrollRows: Int?
    /// 自动滚轮从上一张已接受的帧起总共发出多少逻辑像素；等待/重试时
    /// 不清零，避免把多次滚动误当作单次步长去匹配周期性卡片。
    private var automaticCommandedPointsSinceAnchor: Int32 = 0
    private var lastUnchangedWasExact = false
    private var lastMismatchHadStationaryBody = false
    /// 飞书同款特征引擎（ORB 特征点配对）。参考帧 = 上一张被接受的画面；
    /// `featureAnchor` 记着它是从哪张原始帧建出来的，对得上就直接复用算好的特征点。
    private let featureStitcher = ScrollFeatureStitcher()
    private var featureAnchor: (image: CGImage, content: CGImage, frame: ScrollFeatureStitcher.Frame)?
    /// 手动模式没有指令步长，拿最近一次被接受的位移当下一帧的先验（周期版式打破平局用）。
    private var lastFeatureRows: Int?
    /// 自动滚动在页尾只挪了不到门槛的量：记下第一次看到的行数和时间。过一会儿还停在
    /// 同一位置，就是真的「最后半步」；弹回去了（画面和参考帧相同）就作废。
    private var pendingSmallStep: (rows: Int, firstSeen: ContinuousClock.Instant)?
    /// 最后半步被重复条带闸门拦下过（页尾是空白边距时会发生）：这个锚点不再重试。
    private var smallStepBlocked = false
    /// 刚拼进去的就是页尾最后半步：到底确认流程接着原来的时间线走，不重来。
    private var pageEndStepAppended = false
    /// 控制条据此显示「自动滚动」还是「授权自动滚动」。手动轮询时刷新，
    /// 用户从系统设置授权回来后按钮文字立刻跟上。
    private(set) var accessibilityTrusted = UIElementDetector.isTrusted
    /// 飞书同款：用户自己的滚轮输入 = 收回自动滚动的控制权。
    private var scrollTakeoverMonitor: Any?
    /// 注入事件专用的事件源：带一个随机标记，用来和用户真实的滚动区分。
    private let automaticScrollSource = CGEventSource(stateID: .hidSystemState)
    private let automaticScrollUserData: Int64 = Int64.random(in: 1 ... Int64(Int32.max))
    private var lastAutomaticScrollPostedAt: Date?
    /// 最近一拍自己发出的滚轮数值（wheel1），用来识别“回声”。
    private var lastAutomaticScrollWheel1: Int64?
    private var automaticCursorGraceUntil: Date?
    /// 锚区的半边长（点）：鼠标离选区中心超过这个距离、或挪出选区，
    /// 才算用户挪了鼠标（见 automaticCursorLeftAnchor）。
    private static let automaticCursorAnchorRadius: CGFloat = 160
    /// 刚进入自动滚动时的宽限期：用户点完按钮手常还在动。
    private static let automaticCursorGraceInterval: TimeInterval = 0.8
    /// 自己注入的滚轮经系统转一手后可能认不出标记；发出后的这一小段里，
    /// 与自己刚发的那一拍一模一样的滚轮事件一律当作回声忽略。
    private static let automaticScrollEchoWindow: TimeInterval = 0.2
    /// 飞书同款：系统「辅助功能」授权框每次启动最多主动弹 3 次，之后只给文字指引。
    private static let maximumAccessibilityPrompts = 3
    private static var accessibilityPromptCount = 0
    #if DEBUG
    private var auditOutputURL: URL?
    #endif
    /// 动态网页的图片懒加载通常会持续 1–3 秒；这段时间只原地重抓，不继续滚。
    private let maximumAutomaticMismatchRounds = 12
    /// 自动滚动一步的距离（点），进入滚动截图时按选区高度取值：
    /// `automaticScrollStep(forSelectionHeight:)`，140…240。
    ///
    /// 早前固定 220 点时实测会回退丢内容，当时没查明原因；本次在 240 点步长上
    /// 查到并兜住了一处真因——周期内容上的方向混叠（见 captureNextFrame）。
    /// 140 点在 700 点视口下仍留 580 点重叠（80%），配准稳定、不丢内容。
    /// （调试包可用 --audit-scroll-step= 临时覆盖，只为实测，见 applyAuditOverrides。）
    private var automaticScrollStep: Int32 = 140
    /// 步长 = 选区高度 ÷ 3，夹在 140…240 之间。下限保证小选区也有过半重叠；
    /// 上限是因为周期内容里步长越大越容易撞上“半个周期”。
    private static func automaticScrollStep(forSelectionHeight height: CGFloat) -> Int32 {
        min(240, max(140, Int32((height / 3).rounded(.down))))
    }
    /// 发出滚轮后、开始抓帧前的固定等待。默认不等：停稳探测自己会“先看到
    /// 画面动了，再等它停”（见 captureSettledFrame），固定干等只是白费时间。
    /// （调试包可用 --audit-scroll-sleep= 临时覆盖，只为对照实测。）
    private var automaticScrollSettleDelay: Duration = .zero
    /// 起步窗口：滚轮发出后最多等这么久看到画面开始动；一直没动才按
    /// “滚不动”处理。比旧的“固定等 120 毫秒再看”对反应慢的页面更宽容。
    private static let automaticScrollStartWindow: Duration = .milliseconds(250)
    /// 连续几拍都没滚动的起步窗口（多半已经到底，正在做到底确认）：页面
    /// 对前面几拍都没反应，再等满整个窗口只是拖长收尾。仍不短于旧的固定等待。
    private static let automaticScrollRepeatWindow: Duration = .milliseconds(150)
    /// 帧数预算。capcap 原值 100，在 140 点步长下只能截到约 1.4 万像素，
    /// 实测 1.9 万像素的页面到 76% 就被截断；放开到 400（约 5.6 万像素，
    /// 仍受 10 万像素的高度上限约束）。
    private let maximumFrames = 400

    private enum FrameCaptureResult {
        case appended
        case prepended
        case unchanged
        case rolledBack
        case duplicateRejected
        case mismatch
        case limitReached
        case failed
    }

    private init() {
        automaticScrollSource?.userData = automaticScrollUserData
    }

    func start(
        on screen: NSScreen? = nil,
        presetRegion: CGRect? = nil,
        source: CaptureSource? = nil
    ) async {
        if isActive {
            // A previous transition may still be alive even if AppKit reordered its
            // non-activating panels behind the target application. A second click
            // must restore that session instead of silently swallowing the action.
            if let targetRect {
                ScrollCaptureStatusBarController.shared.show(
                    on: screen,
                    targetRect: targetRect
                )
                Self.logger.notice("Restored active scroll capture interface")
            }
            return
        }
        guard !isPreparing else {
            Self.logger.notice("Ignored start request while scroll capture is preparing")
            return
        }
        isPreparing = true
        defer { isPreparing = false }
        guard await ScreenCapturePermissionController.shared.ensurePermission(
            for: .scrollCapture,
            on: screen
        ) else {
            Self.logger.error("Scroll capture screen permission was not granted")
            return
        }

        // 预设选区（从确认画面「滚动长图」转入）时跳过框选
        var pointsRect = presetRegion
        var captureSource = source
        if pointsRect == nil {
            statusMessage = "请框选需要滚动的内容"
            guard let selection = await RegionSelectionOverlay().selectRegion(initialMode: .scroll) else { return }
            // 模式条被改成了别的项：交给编排器按新模式走（飞书同款——
            // 框选途中改主意不用退出重来）。
            if selection.mode != .scroll {
                await CaptureOrchestrator.shared.route(mode: selection.mode, selection: selection)
                return
            }
            pointsRect = selection.pointsRect
            captureSource = selection.source
        }
        guard let pointsRect else { return }

        targetRect = pointsRect
        targetProcessID = captureSource?.processID
        // 飞书同款：自动滚动是主角。已授权辅助功能且认得出目标应用就直接自动滚；
        // 否则退回手动，原因和开通办法由控制条说清楚（见 manualReadyInstruction）。
        accessibilityTrusted = UIElementDetector.isTrusted
        mode = accessibilityTrusted && targetProcessID != nil ? .automatic : .manual
        // 步长随选区高度走：选区越高一步滚得越远，重叠区始终占到三分之二；
        // 小选区保底 140，大选区封顶 240。
        automaticScrollStep = Self.automaticScrollStep(forSelectionHeight: pointsRect.height)
        #if DEBUG
        applyAuditOverrides()
        #endif
        Self.logger.notice(
            "Locked target region width=\(Int(pointsRect.width), privacy: .public) height=\(Int(pointsRect.height), privacy: .public) mode=\(self.mode.rawValue, privacy: .public) accessibilityTrusted=\(UIElementDetector.isTrusted, privacy: .public) targetPID=\(self.targetProcessID ?? -1, privacy: .public)"
        )
        isActive = true
        isPaused = false
        isFinishing = false
        isAwaitingStart = true
        capturedFrameCount = 0
        stitchedHeight = 0
        livePreviewImage = nil
        statusMessage = "区域已锁定，正在准备长图"

        // Activate the captured application before creating the non-activating
        // status panels. Doing this in the opposite order lets macOS reorder the
        // freshly-created panels during app/Space activation, leaving an active
        // capture session with no visible outline or controls.
        activateTargetApplication()
        try? await Task.sleep(for: .milliseconds(100))
        guard isActive else { return }
        ScrollCaptureStatusBarController.shared.show(on: screen, targetRect: pointsRect)

        // 等待目标应用重新成为前台，也确保选区/确认蒙层已从 WindowServer 退场。
        try? await Task.sleep(for: .milliseconds(80))
        guard isActive else { return }

        do {
            let first = try await engine.capture(.region(pointsRect))
            // 首帧抓取期间用户仍可按 Esc；若已取消，不得把迟到的帧重新写回状态。
            guard isActive else { return }
            previousImage = first.image
            featureAnchor = nil
            pendingSmallStep = nil
            smallStepBlocked = false
            lastFeatureRows = nil
            fixedBandsLocked = false
            fixedTopPx = 0
            fixedBottomPx = 0
            fixedHeaderImage = nil
            fixedFooterImage = nil
            segments = [first.image]
            tracker = ScrollRangeTracker(frameHeight: first.image.height)
            // 头尾缓存必须与后续追加时用同一套采样网格，否则同一段内容
            // 在头尾与新增段上是两套采样点，均差会带系统性偏移。
            let firstRows = Self.grayRowVectors(
                Self.grayscale(first.image, width: Self.fineGrayWidth) ?? GrayImage(width: 0, height: 0, pixels: [])
            )
            stitchHeadRows = Array(firstRows.prefix(600))
            stitchTailRows = Array(firstRows.suffix(600))
            scaleFactor = first.scaleFactor
            displayID = first.displayID
            capturedFrameCount = 1
            stitchedHeight = first.image.height
            updateLivePreview()
            statusMessage = mode == .automatic
                ? "点击“开始滚动”后自动向下滚动；可先把页面调到顶部"
                : manualReadyInstruction
            // The first ScreenCaptureKit request can itself cause a WindowServer
            // ordering pass. Reassert the panels once the session is ready so the
            // visible UI and the active controller cannot diverge.
            ScrollCaptureStatusBarController.shared.bringToFront()
            Self.logger.notice(
                "Captured first frame width=\(first.image.width, privacy: .public) height=\(first.image.height, privacy: .public)"
            )
        } catch {
            Self.logger.error(
                "First frame capture failed: \(String(describing: error), privacy: .public)"
            )
            isActive = false
            ScrollCaptureStatusBarController.shared.dismiss()
            restoreAutomaticCursor()
            reset()
            statusMessage = "滚动截图启动失败"
            showError("无法开始滚动截图：\(error.localizedDescription)")
        }
    }

    /// 飞书式两段确认：选区锁定后先保留边界和首帧预览，用户明确开始才滚动。
    /// 这样误选窗口或滚动容器时可以直接取消，不会一松手就把页面带走。
    func beginCapture() async {
        guard isActive, isAwaitingStart, !isPreparing,
              let targetRect, previousImage != nil, !isFinishing else { return }
        isPreparing = true
        defer { isPreparing = false }
        statusMessage = "正在确认滚动起点…"
        // 用户可以在锁定选区后先滚到内容顶部；真正开始时必须重抓首帧，
        // 否则旧画面与新位置可能相隔数屏，之后永远找不到重叠。
        do {
            let first = try await engine.capture(.region(targetRect))
            guard isActive, isAwaitingStart, !isFinishing, !Task.isCancelled else { return }
            previousImage = first.image
            segments = [first.image]
            tracker = ScrollRangeTracker(frameHeight: first.image.height)
            let firstRows = Self.grayRowVectors(
                Self.grayscale(first.image, width: Self.fineGrayWidth) ?? GrayImage(width: 0, height: 0, pixels: [])
            )
            stitchHeadRows = Array(firstRows.prefix(600))
            stitchTailRows = Array(firstRows.suffix(600))
            fixedBandsLocked = false
            fixedTopPx = 0
            fixedBottomPx = 0
            fixedHeaderImage = nil
            fixedFooterImage = nil
            scrollbarWidthPx = 0
            scrollbarDetected = false
            stickyHeaderPx = 0
            stickyHeaderDetectionDone = false
            stickyHeaderSamplesTaken = 0
            lastSampledScrollRows = nil
            lastScrollDirection = nil
            featureAnchor = nil
            pendingSmallStep = nil
            smallStepBlocked = false
            lastFeatureRows = nil
            scaleFactor = first.scaleFactor
            displayID = first.displayID
            capturedFrameCount = 1
            stitchedHeight = first.image.height
            updateLivePreview()
        } catch {
            Self.logger.error("Failed to refresh scroll starting frame: \(String(describing: error), privacy: .public)")
            statusMessage = "起始位置抓取失败；请再点一次“开始滚动”"
            return
        }
        isAwaitingStart = false
        isPaused = false
        unchangedRounds = 0
        mismatchRounds = 0
        endVerificationAttempted = false
        hasObservedGrowth = false
        automaticCommandedPointsSinceAnchor = 0
        lastUnchangedWasExact = false
        if mode == .automatic {
            prepareAutomaticCursor()
            installScrollTakeoverMonitor()
            statusMessage = automaticCaptureInstruction
        } else {
            refreshAccessibilityTrust()
            statusMessage = manualCaptureInstruction
        }
        Self.logger.notice("Capture polling began in mode=\(self.mode.rawValue, privacy: .public)")
        beginPolling()
    }

    func stop() async {
        guard isActive, !isFinishing else { return }
        guard !segments.isEmpty else {
            cancel()
            return
        }
        isFinishing = true
        isActive = false
        isAwaitingStart = false
        captureTask?.cancel()
        captureTask = nil
        removeScrollTakeoverMonitor()
        restoreAutomaticCursor()

        // capcap 式收尾补帧：最后一次滚动状态不遗漏（无新增时为无害空转）
        if previousImage != nil {
            let settled = await captureSettledFrame(previous: previousImage)
            if let settled {
                _ = await captureNextFrame(stabilized: settled, allowWhileFinishing: true)
            }
        }

        statusMessage = "正在生成长图…"
        ScrollCaptureStatusBarController.shared.dismiss()

        guard let image = renderSegments() else {
            Self.logger.error("Failed to render \(self.segments.count, privacy: .public) scroll segments")
            isFinishing = false
            reset()
            showError("长图生成失败，请重试。")
            return
        }
        #if DEBUG
        if let auditOutputURL, !Self.keepsAuditResultBarOpen {
            let frameCount = capturedFrameCount
            let wroteImage = writeAuditImage(image, to: auditOutputURL)
            reset(keepStatus: true)
            statusMessage = wroteImage
                ? "验收长图已生成：\(frameCount) 段，\(image.height) 像素高"
                : "验收长图导出失败"
            return
        }
        #endif
        let frame = CapturedFrame(
            image: image,
            scaleFactor: scaleFactor,
            displayID: displayID
        )
        Self.logger.notice(
            "Rendered scroll capture frames=\(self.capturedFrameCount, privacy: .public) height=\(image.height, privacy: .public)"
        )
        reset(keepStatus: true)
        ScreenCapture.shared.playShutterSound()
        // 结果直出（飞书同款）：长图预览 + 编辑/下载/取消/保存到剪贴板，
        // 不再把用户丢回确认台。
        ScrollCaptureStatusBarController.shared.dismiss()
        await CaptureOrchestrator.shared.presentScrollCaptureResult(
            frame,
            on: NSScreen.main
        )
    }

    func cancel() {
        captureTask?.cancel()
        captureTask = nil
        isActive = false
        isFinishing = false
        isAwaitingStart = false
        removeScrollTakeoverMonitor()
        restoreAutomaticCursor()
        ScrollCaptureStatusBarController.shared.dismiss()
        reset()
    }

    func handleEscape() async {
        if isAwaitingStart {
            cancel()
        } else {
            await stop()
        }
    }

    func togglePause() {
        guard isActive, !isAwaitingStart, !isFinishing else { return }
        isPaused.toggle()
        if isPaused {
            statusMessage = "已暂停；画面不会继续滚动或拼接"
        } else if mode == .automatic {
            // 暂停期间鼠标多半已被挪去点按钮：恢复时重新对准选区中心并重给宽限期，
            // 否则下一拍会把这段挪动当成“用户要接管”而又立刻停手。
            prepareAutomaticCursor()
            statusMessage = automaticCaptureInstruction
        } else {
            statusMessage = manualCaptureInstruction
        }
    }

    /// 控制条上那颗胶囊（飞书的「自动滚动 / 停止自动滚动」）。
    func toggleMode() {
        guard isActive, !isFinishing else { return }
        if mode == .automatic {
            switchToManual(reason: "已改为手动滚动；点“自动滚动”可恢复")
            return
        }

        guard targetProcessID != nil else {
            statusMessage = "没有识别到目标应用，无法自动滚动；请在选区内手动滚动"
            Self.logger.notice("Automatic mode unavailable hasTargetProcess=false")
            return
        }
        refreshAccessibilityTrust()
        guard accessibilityTrusted else {
            requestAutomaticScrollAccess()
            return
        }
        enterAutomaticMode()
    }

    /// 飞书同款：想用自动滚动时才要「辅助功能」权限。系统授权框每次启动最多
    /// 主动弹 3 次（飞书的上限同样是 3 次），之后只在控制条上给开通路径；
    /// 用户从系统设置授权回来后不用重开截图，再点一次胶囊即生效。
    private func requestAutomaticScrollAccess() {
        if Self.accessibilityPromptCount < Self.maximumAccessibilityPrompts {
            Self.accessibilityPromptCount += 1
            UIElementDetector.requestAccess()
            Self.logger.notice(
                "Requested accessibility permission for automatic scrolling count=\(Self.accessibilityPromptCount, privacy: .public)"
            )
        }
        refreshAccessibilityTrust()
        if accessibilityTrusted {
            enterAutomaticMode()
            return
        }
        statusMessage = isAwaitingStart
            ? "自动滚动需要「辅助功能」权限；到 系统设置 › 隐私与安全性 › 辅助功能 勾选 Rune 后再点"
            : "未授权辅助功能，暂为手动滚动；到 系统设置 › 隐私与安全性 › 辅助功能 勾选 Rune 后点“自动滚动”"
    }

    private func enterAutomaticMode() {
        mode = .automatic
        isPaused = false
        unchangedRounds = 0
        mismatchRounds = 0
        endVerificationAttempted = false
        hasObservedGrowth = false
        lastSampledScrollRows = nil
        lastScrollDirection = .down
        automaticCommandedPointsSinceAnchor = 0
        lastUnchangedWasExact = false
        lastFeatureRows = nil
        pendingSmallStep = nil
        smallStepBlocked = false
        activateTargetApplication()
        installScrollTakeoverMonitor()
        if isAwaitingStart {
            statusMessage = "已切换自动滚动；点击“开始滚动”"
        } else {
            prepareAutomaticCursor()
            statusMessage = automaticCaptureInstruction
        }
    }

    private func refreshAccessibilityTrust() {
        let trusted = UIElementDetector.isTrusted
        if trusted != accessibilityTrusted {
            accessibilityTrusted = trusted
            Self.logger.notice("Accessibility trust changed trusted=\(trusted, privacy: .public)")
        }
    }

    private func beginPolling() {
        unchangedRounds = 0
        mismatchRounds = 0
        endVerificationAttempted = false
        hasObservedGrowth = false
        captureTask?.cancel()
        captureTask = Task { [weak self] in
            // 匹配失败通常发生在网页仍在惯性滚动、动画或懒加载时。失败后必须
            // 原地重抓，不能继续发送滚轮事件，否则位移会叠加到彻底失去重叠。
            var retryWithoutScrolling = false
            var uncertainStationaryRounds = 0
            var endVerificationStartedAt: Date?
            var endVerificationProbeCount = 0
            var wasPaused = false
            while !Task.isCancelled {
                guard !Task.isCancelled, let self, self.isActive else { break }

                if self.isPaused {
                    wasPaused = true
                    try? await Task.sleep(for: .milliseconds(180))
                    continue
                }
                if wasPaused {
                    // 暂停期间可能加载了新内容，墙钟时间不能算作
                    // 已经观察过的“到底确认”。恢复后先原地取证。
                    wasPaused = false
                    self.endVerificationAttempted = false
                    self.unchangedRounds = 0
                    endVerificationStartedAt = nil
                    endVerificationProbeCount = 0
                    retryWithoutScrolling = true
                }

                let result: FrameCaptureResult
                if self.mode == .automatic {
                if retryWithoutScrolling {
                    // 失配后的重看给页面留出收尾时间；只是“上一拍没动”的原地
                    // 再看不用等那么久（停稳探测自己有起步窗口）。
                    // 等待里带一点随机量：页面动画若是周期性的（轮播、闪烁），固定节拍的重试
                    // 可能每次都撞在同一个相位上，一遍遍得到同一个失败结果（实测动画页卡了
                    // 三分钟）；错开相位，下一次抓到的画面就不一样了。
                    try? await Task.sleep(for: .milliseconds(
                        self.unchangedRounds > 0 ? Int.random(in: 50...130) : Int.random(in: 240...320)
                    ))
                } else {
                        // 滚轮事件落在光标处，所以每一拍都会把光标按回选区中心。
                        // 用户把鼠标挪开 = 想自己来：必须先停手，否则鼠标会被
                        // 反复拽回中心，连「完成」都点不到。
                        if self.automaticCursorLeftAnchor() {
                            Self.logger.notice("Pointer left the selection anchor; handing scrolling back to the user")
                            self.handScrollingBackToUser(reason: "鼠标已移动，自动滚动已停止；点“自动滚动”继续，或直接手动滚动")
                            continue
                        }
                        self.postAutomaticScroll()
                        try? await Task.sleep(for: self.automaticScrollSettleDelay)
                    }
                    // 飞书同款「连续取帧、逐帧拼接」：发完滚轮马上抓帧交给特征引擎
                    // （它逐像素核验位移），画面落到终点就直接拼，不再干等「停稳」；
                    // 页面没响应、还在动画中途、对不上时才退回稳定门（captureSettledFrame）。
                    // 调试包用 --audit-scroll-sleep= 固定等待时关掉这条快路，方便对照实测。
                    let settleStarted = ContinuousClock.now
                    let optimistic = self.automaticScrollSettleDelay == .zero
                    let stabilized = optimistic ? nil : await self.captureSettledFrame(previous: self.previousImage)
                    let settleEnded = ContinuousClock.now
                    guard !Task.isCancelled, self.isActive else { break }
                    result = await self.captureNextFrame(stabilized: stabilized, optimistic: optimistic)
                    // 每拍的耗时拆解：等画面停稳用了多久、配准拼接用了多久，
                    // 提速只动这两段里真正慢的那一段。
                    Self.logger.debug(
                        "Automatic step settleMs=\(Self.milliseconds(settleStarted.duration(to: settleEnded)), privacy: .public) registerMs=\(Self.milliseconds(settleEnded.duration(to: .now)), privacy: .public)"
                    )
                } else {
                    // 用户可能刚去系统设置把「辅助功能」打开了：每拍核对一次，
                    // 控制条上的胶囊才能从「授权自动滚动」变回「自动滚动」。
                    self.refreshAccessibilityTrust()
                    try? await Task.sleep(for: .milliseconds(260))
                    guard !Task.isCancelled, self.isActive else { break }
                    result = await self.captureNextFrame()
                }

                switch result {
                case .appended, .prepended:
                    retryWithoutScrolling = false
                    uncertainStationaryRounds = 0
                    self.automaticCommandedPointsSinceAnchor = 0
                    self.hasObservedGrowth = true
                    self.unchangedRounds = 0
                    self.mismatchRounds = 0
                    if self.pageEndStepAppended {
                        // 页尾最后半步是在到底确认期间拼进去的（位置已经停稳 0.7 秒）：
                        // 确认流程接着原来的时间线走完，省掉重来一遍的一秒多。
                        self.pageEndStepAppended = false
                    } else {
                        self.endVerificationAttempted = false
                        endVerificationStartedAt = nil
                        endVerificationProbeCount = 0
                    }

                case .unchanged:
                    self.mismatchRounds = 0
                    guard self.mode == .automatic else { continue }
                    guard self.lastUnchangedWasExact else {
                        // 动图、光标或懒加载会使画面接近静止但字节不同。
                        // 原地等有限次数；不能无限发滚轮，更不能当作到底。
                        uncertainStationaryRounds += 1
                        retryWithoutScrolling = true
                        self.unchangedRounds = 0
                        self.endVerificationAttempted = false
                        endVerificationStartedAt = nil
                        endVerificationProbeCount = 0
                        if uncertainStationaryRounds >= 8 {
                            self.switchToManual(
                                reason: "页面持续变化，无法确认到底；已切到手动，请检查后完成"
                            )
                        } else {
                            self.statusMessage = "画面还在变化，正在等待稳定…"
                        }
                        continue
                    }
                    uncertainStationaryRounds = 0
                    // 画面没动：下一拍先原地再看一眼，不急着再发滚轮。页面偶尔
                    // 会比抓帧慢半拍才响应，连发两拍就会一步跨出两倍距离。
                    retryWithoutScrolling = true
                    // 完全相同的画面通常表示之前的滚轮命令没有推进锚点。
                    // 不能把这些疑似无效命令继续累加，否则稍后内容加载时
                    // 位移上限会膨胀到整屏，周期卡片又能造成跳页。
                    self.automaticCommandedPointsSinceAnchor = 0
                    self.unchangedRounds += 1
                    if self.hasObservedGrowth, self.unchangedRounds >= 3 {
                        if !self.endVerificationAttempted {
                            // Snapboard 式到底验证：先补一次更长的滚动再确认，
                            // 避免网页加载慢被误判到底而提前收工。
                            self.endVerificationAttempted = true
                            endVerificationStartedAt = Date()
                            endVerificationProbeCount = 0
                            Self.logger.notice("End-of-page verification scroll")
                            self.postAutomaticScroll(multiplier: 2)
                            // 验证滚轮已经发出；下一轮先观察它的结果，
                            // 不能再叠加普通滚轮后才抓帧。
                            retryWithoutScrolling = true
                            self.statusMessage = "正在确认是否已到底部…"
                        } else {
                            // 懒加载可能在当前视口下方追加内容，画面不会
                            // 自动跟着滚动。等待期间最多补三次小步探测
                            // （每 0.6 秒一次），每次先观察结果，绝不连发滚轮；
                            // 2.4 秒内画面一直没动就收工（旧值 1 秒一次、等满 4 秒）。
                            let elapsed = endVerificationStartedAt.map {
                                Date().timeIntervalSince($0)
                            } ?? 0
                            let nextProbeTime = Double(endVerificationProbeCount + 1) * 0.6
                            if endVerificationProbeCount < 3, elapsed >= nextProbeTime {
                                self.postAutomaticScroll()
                                endVerificationProbeCount += 1
                                retryWithoutScrolling = true
                                self.statusMessage = "正在检查页面下方是否有新内容…"
                                continue
                            }
                            if endVerificationProbeCount >= 3, elapsed >= 2.4 {
                                await self.stop()
                                return
                            }
                            retryWithoutScrolling = true
                            self.statusMessage = "正在等待页面完成加载…"
                        }
                    }
                    if !self.hasObservedGrowth, self.unchangedRounds >= 4 {
                        self.switchToManual(
                            reason: "目标应用没有响应自动滚动，已切到手动模式"
                        )
                    }

                case .rolledBack:
                    // 回退到已捕获区间：不重复拼接，也不计入到底轮数。
                    retryWithoutScrolling = false
                    uncertainStationaryRounds = 0
                    self.automaticCommandedPointsSinceAnchor = 0
                    self.mismatchRounds = 0
                    self.unchangedRounds = 0
                    self.endVerificationAttempted = false
                    endVerificationStartedAt = nil
                    endVerificationProbeCount = 0
                    self.statusMessage = "已回退；滚到新内容后会继续拼接"

                case .duplicateRejected:
                    // 闸门拦截（锚点未推进）：手动模式等用户回滚重新对齐；
                    // 自动模式不再向前滚，以免锚点停在旧内容而页面一路滚到
                    // 底部，最后导出一张看似完整、实际漏掉后半段的图。
                    self.unchangedRounds = 0
                    uncertainStationaryRounds = 0
                    self.endVerificationAttempted = false
                    endVerificationStartedAt = nil
                    endVerificationProbeCount = 0
                    if self.mode == .automatic {
                        self.mismatchRounds += 1
                        retryWithoutScrolling = true
                        if self.mismatchRounds >= 3 {
                            self.switchToManual(
                                reason: "页面内容疑似重复，已切到手动；请稍回滚后慢一点"
                            )
                        } else {
                            self.statusMessage = "疑似重复内容已拦截，等待重新对齐…"
                        }
                    } else {
                        self.mismatchRounds = 0
                        self.statusMessage = "疑似重复内容已拦截；请稍微回滚后继续"
                    }

                case .mismatch:
                    uncertainStationaryRounds = 0
                    // 在“到底确认”期间，文档可能在视口下方追加内容：
                    // 底缘露出新卡片或滚动条改变，会使当前帧无法配准。
                    // 只有正文主体仍静止、变化局限在边缘时，才用剩余
                    // 的小步探测寻找新增段；正文真动了则不能再滚。
                    if self.mode == .automatic,
                       self.endVerificationAttempted,
                       self.lastMismatchHadStationaryBody,
                       let endVerificationStartedAt,
                       endVerificationProbeCount < 4 {
                        let elapsed = Date().timeIntervalSince(endVerificationStartedAt)
                        let nextProbeTime = Double(endVerificationProbeCount + 1) * 1.5
                        if elapsed >= nextProbeTime {
                            self.postAutomaticScroll()
                            endVerificationProbeCount += 1
                        }
                        retryWithoutScrolling = true
                        self.mismatchRounds = 0
                        self.statusMessage = "页面可能新增内容，正在分次向下确认…"
                        continue
                    }
                    self.mismatchRounds += 1
                    self.unchangedRounds = 0
                    self.endVerificationAttempted = false
                    endVerificationStartedAt = nil
                    endVerificationProbeCount = 0
                    if self.mismatchRounds == 1 {
                        Self.logger.notice("Frame overlap mismatch")
                    }
                    if self.mode == .automatic,
                       self.mismatchRounds < self.maximumAutomaticMismatchRounds {
                        retryWithoutScrolling = true
                        self.statusMessage = "页面仍在变化，正在等待稳定后继续"
                    } else if self.mode == .automatic {
                        retryWithoutScrolling = false
                        self.switchToManual(
                            reason: "页面变化太快，已切到手动；请慢一点滚动"
                        )
                    } else if self.mode == .manual {
                        self.statusMessage = "没有找到重叠区域；请稍微回滚后慢一点"
                    }

                case .limitReached:
                    await self.stop()
                    return

                case .failed:
                    uncertainStationaryRounds = 0
                    retryWithoutScrolling = self.mode == .automatic
                    self.unchangedRounds = 0
                    self.endVerificationAttempted = false
                    endVerificationStartedAt = nil
                    endVerificationProbeCount = 0
                    if self.mode == .manual {
                        self.statusMessage = "暂时没有抓到画面；可继续滚动或点完成"
                    }
                }
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
    }

    /// 画面变化量阈值：两张图"看起来一样"的最大中位行差（0–255）。
    ///
    /// 滚动时整屏内容换位，每一行都变了 → 中位行差很大；
    /// 停下来之后只剩一小块在动（直播红点、轮播图、光标、懒加载占位），
    /// 受影响的行只占少数 → 中位行差几乎为 0。
    /// 用中位数而不是均值/逐字节比对，就是为了让"局部动画"不再冒充"页面在滚"。
    private static let quietMotionThreshold: Double = 2.0
    /// 运动探针缩略图宽度。小到可以当帧率工具用，大到足以分辨整屏换位。
    private static let motionProbeWidth = 96

    /// 两帧之间的"画面变化量"：逐行平均绝对差的中位数（0–255）。
    ///
    /// 中位数是这里的关键：均值会被一小块动画拉高（中位数不会），
    /// 逐字节相等又会被任何一个像素变化否掉。
    private static func medianRowDifference(_ previous: GrayImage, _ current: GrayImage) -> Double {
        guard previous.width == current.width,
              previous.height == current.height,
              previous.width > 0, previous.height > 0 else { return 255 }
        var rowDifferences: [Double] = []
        rowDifferences.reserveCapacity(previous.height)
        for row in 0..<previous.height {
            let offset = row * previous.width
            var total = 0
            for column in 0..<previous.width {
                let index = offset + column
                total += abs(Int(previous.pixels[index]) - Int(current.pixels[index]))
            }
            rowDifferences.append(Double(total) / Double(previous.width))
        }
        rowDifferences.sort()
        let middle = rowDifferences.count / 2
        if rowDifferences.count % 2 == 1 {
            return rowDifferences[middle]
        }
        return (rowDifferences[middle - 1] + rowDifferences[middle]) / 2
    }

    /// 两张图是否"看起来一样"（只有局部小动画在动）。
    static func framesLookIdentical(_ lhs: CGImage, _ rhs: CGImage) -> Bool {
        guard let left = grayscale(lhs, width: motionProbeWidth),
              let right = grayscale(rhs, width: motionProbeWidth) else { return false }
        return medianRowDifference(left, right) <= quietMotionThreshold
    }

    /// 停稳帧：按**画面变化量**判断页面停下没有。
    ///
    /// 旧判据是"连续两帧字节完全相同"——比任何真实网页都严格：直播红点、
    /// 轮播图、光标、懒加载占位，任何一处动画都会让画面永远不"完全相同"，
    /// 于是每滚一步都要把 20 轮预算全部耗光（实测一步 2–3 秒），最后交出
    /// 一帧滚到一半的脏画面，而且到底后也认不出"已经到底"，
    /// 只能甩一句"页面持续变化"让用户自己点完成。
    ///
    /// 现在改成和飞书一个思路：滚动时整屏在动（变化量大），停下后只有一小块
    /// 在闪（变化量极小）。用中位行差当停稳判据，局部动画不再冒充"还在滚"。
    ///
    /// 第一帧拿上一段定格帧当基准（下称“滚动前画面”）。
    ///
    /// **先看到动，再等它停**：发完滚轮立刻抓帧，拿到的可能还是滚动前的画面
    /// （抓帧比页面响应快）。如果把这一帧当成“页面没动 = 到底了”，下一步就会
    /// 误判——实测直接删掉固定等待后，长图在第 2 段就卡死。所以先用一小段
    /// “起步窗口”等画面相对滚动前画面发生变化：窗口内动了，才进入停稳判定；
    /// 一直没动才是真的“滚不动”（到底 / 滚轮落空），交回上层走到底确认。
    /// 实测 Safari 收到滚轮后 30 毫秒内画面就已在终点，于是每拍省下原先
    /// 固定等待的 120 毫秒；带滚动动画的页面仍由停稳判定等到动画结束。
    private func captureSettledFrame(previous: CGImage?) async -> CGImage? {
        guard let targetRect else { return nil }
        let referenceProbe = previous.flatMap { Self.grayscale($0, width: Self.motionProbeWidth) }
        var previousProbe = referenceProbe
        var lastFrame: CGImage?
        var quietRounds = 0
        var waitMilliseconds = 16
        // 没有滚动前画面可对照时无从判断“动没动”，直接按动过处理。
        var hasStartedMoving = referenceProbe == nil
        let started = ContinuousClock.now
        #if DEBUG
        var probeLog = [String]()
        #endif
        // 轮询包进内嵌函数：每条返回路径都经过同一条探测日志。
        func settle() async -> CGImage? {
            // 预算从 20 轮降到 16 轮：真页面停稳只需要 2–3 轮，
            // 剩下的余量留给"滚不动"的情况去走到底确认流程。
            for _ in 0..<16 {
                guard !Task.isCancelled else { return lastFrame }
                guard let frame = try? await engine.capture(.region(targetRect)).image else {
                    try? await Task.sleep(for: .milliseconds(30))
                    continue
                }
                guard let probe = Self.grayscale(frame, width: Self.motionProbeWidth) else {
                    lastFrame = frame
                    try? await Task.sleep(for: .milliseconds(waitMilliseconds))
                    waitMilliseconds = min(waitMilliseconds * 3 / 2, 60)
                    continue
                }
                if let previousProbe {
                    let motion = Self.medianRowDifference(previousProbe, probe)
                    // 相对滚动前画面的变化量：页面到底动没动。
                    let referenceMotion = referenceProbe.map { Self.medianRowDifference($0, probe) }
                    #if DEBUG
                    probeLog.append("t=\(Self.milliseconds(started.duration(to: .now))) r=\(referenceMotion ?? -1) m=\(motion)")
                    #endif
                    if !hasStartedMoving {
                        if let referenceMotion, referenceMotion > Self.quietMotionThreshold {
                            hasStartedMoving = true
                        } else if started.duration(to: .now)
                            < (unchangedRounds == 0 ? Self.automaticScrollStartWindow : Self.automaticScrollRepeatWindow) {
                            try? await Task.sleep(for: .milliseconds(waitMilliseconds))
                            waitMilliseconds = min(waitMilliseconds * 3 / 2, 60)
                            continue
                        } else {
                            return frame
                        }
                    }
                    if motion <= Self.quietMotionThreshold {
                        quietRounds += 1
                        // 变化量为 0 = 两帧看起来一模一样 = 页面已经停稳
                        // （只剩个别像素在动，中位行差仍是 0）。
                        // 差一点安静 = 还在收尾，再等一轮确认。
                        if quietRounds >= 2 || motion < 0.05 { return frame }
                    } else {
                        quietRounds = 0
                    }
                }
                previousProbe = probe
                lastFrame = frame
                try? await Task.sleep(for: .milliseconds(waitMilliseconds))
                waitMilliseconds = min(waitMilliseconds * 3 / 2, 60)
            }
            return lastFrame
        }
        let settled = await settle()
        #if DEBUG
        Self.logger.debug("Settle probes \(probeLog.joined(separator: " "), privacy: .public)")
        #endif
        return settled
    }

    /// 右缘 `edgeWidth` 像素、1:1 灰度条带（滚动条检测需要列级分辨率，
    /// 192 宽的缩略图不够）。
    private static func grayEdgeStrip(image: CGImage, edgeWidth: Int) -> GrayImage? {
        let width = min(edgeWidth, image.width)
        let height = image.height
        guard width > 4, height > 4 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let created = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let base = bytes.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            context.interpolationQuality = .none
            context.draw(
                image,
                in: CGRect(x: CGFloat(image.width - width), y: 0, width: CGFloat(width), height: CGFloat(height))
            )
            return true
        }
        return created ? GrayImage(width: width, height: height, pixels: pixels) : nil
    }

    /// 同尺寸整帧的灰度行采样向量（每行 24 列），供重复条带闸门比对。
    /// 不能单独缩小裁下来的新条带：与首帧采用不同的缩放比例/采样起点后，
    /// 原本同一行也会算出不同亮度，导致重复内容漏拦。
    private static func grayRowVectors(_ image: CGImage) -> [[UInt8]] {
        guard let gray = grayscale(image) else { return [] }
        return grayRowVectors(gray)
    }

    private static func grayRowVectors(_ gray: GrayImage) -> [[UInt8]] {
        let sampleCount = 24
        var vectors: [[UInt8]] = []
        vectors.reserveCapacity(gray.height)
        for y in 0..<gray.height {
            var row: [UInt8] = []
            row.reserveCapacity(sampleCount)
            for sample in 0..<sampleCount {
                let x = min(gray.width - 1, sample * gray.width / sampleCount)
                row.append(gray.pixels[y * gray.width + x])
            }
            vectors.append(row)
        }
        return vectors
    }

    /// 固定栏只决定一次，并把首帧换成相同的内容视口；之后每帧都在这个
    /// 视口中测位移和裁新内容。固定栏自身留到最终绘图时各放一次。
    private func establishFixedBands(
        _ bands: ScrollFixedBands,
        firstImage: CGImage,
        grayHeight: Int
    ) -> Bool {
        guard grayHeight > 0 else { return false }
        let top = Int((Double(bands.topRows) / Double(grayHeight)
            * Double(firstImage.height)).rounded())
        let bottom = Int((Double(bands.bottomRows) / Double(grayHeight)
            * Double(firstImage.height)).rounded())
        guard top >= 0, bottom >= 0,
              top + bottom < firstImage.height * 2 / 5 else { return false }
        let contentHeight = firstImage.height - top - bottom
        guard contentHeight >= 80,
              let content = firstImage.cropping(to: CGRect(
                x: 0, y: top, width: firstImage.width, height: contentHeight
              )) else { return false }
        let header = top > 0
            ? firstImage.cropping(to: CGRect(x: 0, y: 0, width: firstImage.width, height: top))
            : nil
        let footer = bottom > 0
            ? firstImage.cropping(to: CGRect(
                x: 0, y: firstImage.height - bottom, width: firstImage.width, height: bottom
              ))
            : nil
        guard (top == 0 || header != nil), (bottom == 0 || footer != nil) else {
            return false
        }
        fixedHeaderImage = header
        fixedFooterImage = footer
        fixedTopPx = top
        fixedBottomPx = bottom
        fixedBandsLocked = true
        segments = [content]
        tracker = ScrollRangeTracker(frameHeight: contentHeight)
        let contentRows = Self.grayRowVectors(content)
        stitchHeadRows = Array(contentRows.prefix(600))
        stitchTailRows = Array(contentRows.suffix(600))

        // 配准裁切范围改变后，早期未确认帧学到的滚动条/吸顶状态不可复用。
        scrollbarWidthPx = 0
        scrollbarDetected = false
        stickyHeaderPx = 0
        stickyHeaderDetectionDone = false
        stickyHeaderSamplesTaken = 0
        Self.logger.notice(
            "Locked fixed bands top=\(top, privacy: .public) bottom=\(bottom, privacy: .public)"
        )
        updateLivePreview()
        return true
    }

    private func discardProvisionalFixedBands(firstImage: CGImage) {
        fixedBandsLocked = false
        fixedTopPx = 0
        fixedBottomPx = 0
        fixedHeaderImage = nil
        fixedFooterImage = nil
        segments = [firstImage]
        tracker = ScrollRangeTracker(frameHeight: firstImage.height)
        let rows = Self.grayRowVectors(firstImage)
        stitchHeadRows = Array(rows.prefix(600))
        stitchTailRows = Array(rows.suffix(600))
        scrollbarWidthPx = 0
        scrollbarDetected = false
        stickyHeaderPx = 0
        stickyHeaderDetectionDone = false
        stickyHeaderSamplesTaken = 0
        updateLivePreview()
    }

    private func contentImage(_ image: CGImage) -> CGImage? {
        guard fixedTopPx > 0 || fixedBottomPx > 0 else { return image }
        let height = image.height - fixedTopPx - fixedBottomPx
        guard height > 0 else { return nil }
        return image.cropping(to: CGRect(
            x: 0, y: fixedTopPx, width: image.width, height: height
        ))
    }

    private var renderedSegments: [CGImage] {
        var images: [CGImage] = []
        if let fixedHeaderImage { images.append(fixedHeaderImage) }
        images.append(contentsOf: segments)
        if let fixedFooterImage { images.append(fixedFooterImage) }
        return images
    }

    /// 一次位移测量的结论（全分辨率有符号行数）。
    private struct DisplacementEstimate {
        /// nil = 相邻帧证据冲突（失配）。
        var rows: Int? = nil
        /// 位移来自长图尾部重锚：自带无歧义校验，不受指令步长上限约束。
        var recoveredFromTail = false
        /// 上一锚帧被动画弄脏、而画面其实没动：调用方换上干净帧并按「未变」处理。
        var anchorWasDirty = false
        /// 指令步长上限（全分辨率行）；nil = 不设上限。
        var maximumRows: Int? = nil
        /// 旧引擎的配准值，供自动模式的「向上位移纠正」使用。
        var visionRows: Int? = nil
        /// 位移已由特征引擎在原始分辨率上逐像素核验，不必再用旧引擎复核。
        var verifiedByFeatures = false
    }

    private func captureNextFrame(
        stabilized: CGImage? = nil,
        allowWhileFinishing: Bool = false,
        optimistic: Bool = false,
        featureHint: (reference: ScrollFeatureStitcher.Frame, frame: ScrollFeatureStitcher.Frame, report: ScrollFeatureStitcher.Report)? = nil
    ) async -> FrameCaptureResult {
        guard let targetRect, let previousImage, var tracker else { return .failed }
        if optimistic {
            return await optimisticCapture(
                targetRect: targetRect, previousImage: previousImage, allowWhileFinishing: allowWhileFinishing
            )
        }
        lastMismatchHadStationaryBody = false
        var provisionalFixedBands = false
        var acceptedFixedBands = false
        // 用户刚接管的那一帧仍然“有账可查”：自动滚动最后一拍滚轮已经发出，
        // 但还没被任何一帧核销。这一帧沿用自动模式的“按指令距离引导配准”，
        // 否则手动模式第一帧要在全范围里找重叠，周期页面（卡片流、表格）很容易
        // 投出错票。只引导这一帧，之后回到纯手动逻辑。
        let guidedByPendingCommand = mode == .manual && automaticCommandedPointsSinceAnchor > 0
        defer {
            if guidedByPendingCommand { automaticCommandedPointsSinceAnchor = 0 }
        }
        defer {
            if provisionalFixedBands && !acceptedFixedBands {
                discardProvisionalFixedBands(firstImage: previousImage)
            }
        }
        guard capturedFrameCount < maximumFrames else {
            statusMessage = "已达到 \(maximumFrames) 帧上限，正在生成当前内容"
            return .limitReached
        }
        do {
            // 分项计时（调试包里才真正记录）：一拍的耗时拆到每一步，
            // 提速只动真正慢的那一段，不靠猜。
            var profiler = StepProfiler()
            let nextImage: CGImage
            if let stabilized {
                nextImage = stabilized
            } else {
                nextImage = try await engine.capture(.region(targetRect)).image
            }
            // 手动轮询可能在抓帧或后台比对的 await 期间遇到“完成/取消”。旧轮询
            // 不得与收尾补帧同时推进同一张图；只有 stop 自己的补帧例外。
            func stillRunning() -> Bool {
                allowWhileFinishing
                    ? isFinishing
                    : (isActive && !isFinishing && !Task.isCancelled)
            }
            guard stillRunning() else { return .failed }
            guard nextImage.width == previousImage.width,
                  nextImage.height == previousImage.height else {
                statusMessage = "画面尺寸发生变化，请保持窗口大小不变"
                return .mismatch
            }
            profiler.lap("capture")
            // "画面看起来一样"而不是"逐字节一样"：动画页滚到底时，两帧只有
            // 红点/轮播在变，用旧的逐字节判据会永远认不出"已经到底"，
            // 只能甩一句"页面持续变化"让用户自己点完成。
            lastUnchangedWasExact = Self.framesLookIdentical(previousImage, nextImage)
            profiler.lap("ident")

            // 只在第一段内容尚未拼入时确定固定栏。一旦改变视口高度，既有
            // 区间坐标就会失效，所以不能在截到一半后再重新裁切。
            if !fixedBandsLocked {
                guard let previousFullGray = Self.grayscale(previousImage),
                      let currentFullGray = Self.grayscale(nextImage) else { return .failed }
                let candidateBands = ScrollFixedBandDetector.detect(
                    previous: previousFullGray.pixels,
                    current: currentFullGray.pixels,
                    width: previousFullGray.width,
                    height: previousFullGray.height
                )
                // 两帧中的相同卡片标题与真正的固定顶栏可能像素完全同形；
                // 自动裁顶栏会永久丢掉聊天内容。向下滚动本就不会重复追加
                // 顶栏，故只处理证据较强、且真实长图已复现问题的底栏。
                let bands = ScrollFixedBands(topRows: 0, bottomRows: candidateBands.bottomRows)
                if bands.topRows > 0 || bands.bottomRows > 0 {
                    guard establishFixedBands(
                        bands,
                        firstImage: previousImage,
                        grayHeight: previousFullGray.height
                    ), let establishedTracker = self.tracker else { return .failed }
                    tracker = establishedTracker
                    provisionalFixedBands = true
                }
            }
            profiler.lap("fixedBands")
            guard let previousContent = contentImage(previousImage),
                  let currentContent = contentImage(nextImage) else { return .failed }
            // 细尺度（480 宽）灰度图：重复条带闸门的行向量取自它。
            guard let currentGray = Self.grayscale(currentContent, width: Self.fineGrayWidth) else {
                return .failed
            }
            let coarseGrayHeight = max(16, Int((
                CGFloat(currentContent.height) * CGFloat(min(Self.coarseGrayWidth, currentContent.width))
                    / CGFloat(currentContent.width)
            )))
            profiler.lap("grayFine")

            // 自动滚动有明确的滚轮距离：既拿来引导配准（周期卡片可能让算法误选
            // 远处的另一张相似卡片），也拿来封顶（指令距离的 1.8 倍）。刚接管的那一帧
            // 还叠加了用户自己滚的那一下，距离不可知，放宽到画面高度的 85%
            // （再大就没有足够重叠可配准了）。
            let commandedPoints = automaticCommandedPointsSinceAnchor > 0
                ? automaticCommandedPointsSinceAnchor : automaticScrollStep
            let commandedFullRows = max(1, Int((CGFloat(commandedPoints) * scaleFactor).rounded()))
            let guided = mode == .automatic || guidedByPendingCommand
            let expectedRows = guided ? commandedFullRows : (lastFeatureRows ?? 0)
            let maximumRows: Int? = mode == .automatic
                ? max(3, Int((Double(commandedFullRows) * 1.8).rounded(.up)))
                : (guidedByPendingCommand ? Int(Double(currentContent.height) * 0.85) : nil)

            // ① 特征引擎（飞书同款：和上一张被接受的画面找特征点、配对，只认竖直位移，
            //    再回到原始分辨率逐像素核验）。
            var estimate = DisplacementEstimate()
            var featureFrame: ScrollFeatureStitcher.Frame?
            var featureReport: ScrollFeatureStitcher.Report?
            var viaSmallStep = false
            if let featureHint,
               let reference = featureReferenceFrame(
                   previousImage: previousImage, previousContent: previousContent
               ), reference === featureHint.reference {
                // 快路已经比对过这一帧（参考帧没换）：直接用结论，不重复找特征点。
                featureFrame = featureHint.frame
                featureReport = featureHint.report
                estimate = DisplacementEstimate(rows: featureHint.report.rows ?? 0, maximumRows: maximumRows)
                estimate.verifiedByFeatures = true
            } else if let reference = featureReferenceFrame(
                previousImage: previousImage, previousContent: previousContent
            ) {
                let measurement = await featureMeasure(
                    reference: reference, currentContent: currentContent, expectedRows: expectedRows
                )
                guard stillRunning() else { return .failed }
                switch measurement {
                case .unchanged:
                    lastUnchangedWasExact = true
                    // 画面回到了参考帧的位置：刚才那一小步是到底后的回弹，作废。
                    pendingSmallStep = nil
                    return .unchanged
                case .moved(let frame, let report):
                    featureFrame = frame
                    featureReport = report
                    estimate = DisplacementEstimate(rows: report.rows ?? 0, maximumRows: maximumRows)
                    estimate.verifiedByFeatures = true
                case .inconclusive:
                    break
                }
            }
            profiler.lap("feature")

            // ② 后备：特征点不够用（或画面在缩放）时，才动用旧引擎
            //    （逐行比像素投票 + Vision 配准 + 仲裁），它自带尾部重锚自愈。
            if estimate.rows == nil, !estimate.anchorWasDirty {
                estimate = legacyEstimate(
                    previousImage: previousImage,
                    previousContent: previousContent,
                    currentImage: nextImage,
                    currentContent: currentContent,
                    guidedByPendingCommand: guidedByPendingCommand
                )
                profiler.lap("legacy")
            }

            if estimate.anchorWasDirty {
                // 画面其实没动，只是上一锚帧脏了：换上干净帧，参考帧随之重建。
                self.previousImage = nextImage
                featureAnchor = nil
                pendingSmallStep = nil
                smallStepBlocked = false
                return .unchanged
            }
            guard var displacement = estimate.rows else { return .mismatch }
            // 指令步长上限防的是相邻帧配准在周期卡片上跳周期。
            if let maximumRows = estimate.maximumRows, !estimate.recoveredFromTail {
                guard abs(displacement) <= maximumRows else {
                    Self.logger.notice(
                        "Automatic scroll displacement exceeded commanded range rows=\(displacement, privacy: .public) max=\(maximumRows, privacy: .public)"
                    )
                    return .mismatch
                }
            }
            guard displacement != 0 else { return .unchanged }
            // 自动滚动只会向下滚。解出“向上”且不是橡皮筋回弹的量级，只可能是
            // 周期内容把测量带偏了——下移 x 和上移“周期 − x”在周期页面（卡片
            // 流、表格行）上长得一模一样，步长接近半个周期时两路测量会各选一边。
            // 实测 240 点步长撞上 482 点周期的页面：配准说下移 240，投票说上移
            // 228，仲裁信了投票，整页悄悄吞掉 468 像素。配准方向对、量级又对得上
            // 就采信配准；对不上宁可判失配重来，也绝不倒着拼。
            // 特征引擎本来就拿指令步长打破周期平局，它仍报「向上」说明画面证据
            // 压根不支持向下，没有可纠正的对象。
            if mode == .automatic, displacement < 0 {
                let bounceLimit = max(12, commandedFullRows / 3)
                if abs(displacement) >= bounceLimit {
                    if let visionRows = estimate.visionRows, visionRows > 0,
                       abs(visionRows - abs(displacement)) <= max(6, currentContent.height * 6 / 100) {
                        Self.logger.notice(
                            "Periodic alias corrected vote=\(displacement, privacy: .public) vision=\(visionRows, privacy: .public) commanded=\(commandedFullRows, privacy: .public)"
                        )
                        displacement = visionRows
                    } else {
                        Self.logger.notice(
                            "Upward displacement rejected in automatic mode rows=\(displacement, privacy: .public) vision=\(estimate.visionRows ?? 0, privacy: .public) commanded=\(commandedFullRows, privacy: .public)"
                        )
                        return .mismatch
                    }
                }
            }
            // "位移小得不像一次滚动"= 页面已经到底，只够橡皮筋回弹一点点。
            // 自动模式下门槛取指令步长的三分之一：页面回弹 11 像素（≈5 点）
            // 却按 140 点去滚动时，它不是"滚动了"，而是"到底了"——必须走
            // 到底确认流程自动收工，而不是当成一次滚动去配准、最后报
            // "页面变化太快"。旧门槛只有 8 像素（4 点），回弹一下就被误判。
            let minimumNewRows: Int
            if mode == .automatic {
                minimumNewRows = max(12, commandedFullRows / 3)
            } else {
                minimumNewRows = max(8, currentContent.height / 200)
            }
            // 例外：页尾最后半步。指令 240 行、页面只剩 14 行时，特征引擎逐像素核验过的
            // 14 行是真位移，不是回弹——但回弹（到底后再滚，画面弹一下又回来）刚出现的
            // 那一瞬和它长得一模一样。所以先记下，停了 0.7 秒还在同一位置才拼进去。
            if mode == .automatic, displacement > 0, abs(displacement) < minimumNewRows,
               !smallStepBlocked, estimate.verifiedByFeatures,
               (featureReport?.residual ?? .infinity) <= Self.featureCleanResidual,
               smallStepHasSettled(rows: displacement) {
                viaSmallStep = true
                Self.logger.notice(
                    "Page-end partial step accepted rows=\(displacement, privacy: .public) minimum=\(minimumNewRows, privacy: .public)"
                )
            } else {
                guard abs(displacement) >= minimumNewRows else { return .unchanged }
            }
            profiler.lap("verify")

            // 无论仲裁最终采用哪一种位移，实际重叠区都必须对得上。特征引擎的
            // 位移已经在原始分辨率上核验过；旧引擎的只量化到缩略图行，要再复核。
            if !estimate.verifiedByFeatures {
                guard let previousGray = Self.grayscale(previousContent, width: Self.fineGrayWidth) else {
                    return .failed
                }
                func overlapScoreFor(_ candidate: Int) -> Double? {
                    let rows = max(1, Int((
                        Double(abs(candidate)) / Double(currentContent.height)
                            * Double(currentGray.height)
                    ).rounded()))
                    return ScrollOverlapDetector.scoreOffset(
                        previous: previousGray.pixels,
                        current: currentGray.pixels,
                        width: previousGray.width,
                        height: previousGray.height,
                        offsetRows: rows,
                        direction: candidate > 0 ? .down : .up
                    )
                }
                if overlapScoreFor(displacement).map({ $0 > 18 }) ?? true {
                    // 相邻帧重叠区对不上：上一帧被弄脏时这是主要症状，
                    // 先试长图尾部重锚，再用同样的 18 分门槛复核。
                    guard let recovered = recoverDisplacementFromStitchedTail(
                        previousGray: previousGray,
                        currentGray: currentGray,
                        currentContent: currentContent
                      ),
                      abs(recovered) >= minimumNewRows,
                      abs(recovered) < currentContent.height,
                      overlapScoreFor(recovered).map({ $0 <= 18 }) ?? false else {
                        return .mismatch
                    }
                    Self.logger.notice(
                        "Recovered displacement from stitched tail rows=\(recovered, privacy: .public)"
                    )
                    estimate.recoveredFromTail = true
                    displacement = recovered
                }
                Self.logger.debug(
                    "Resolved displacement rows=\(displacement, privacy: .public) vision=\(estimate.visionRows ?? 0, privacy: .public) max=\(estimate.maximumRows ?? -1, privacy: .public)"
                )
            } else if let featureReport {
                Self.logger.debug(
                    "Feature displacement rows=\(displacement, privacy: .public) matches=\(featureReport.matches, privacy: .public) keypoints=\(featureReport.keypoints, privacy: .public) residual=\(featureReport.residual, privacy: .public) cost=\(Int(featureReport.costMilliseconds)) expected=\(expectedRows) maximum=\(estimate.maximumRows ?? -1, privacy: .public)"
                )
            }

            // ③ 区间跟踪 + 重复条带闸门（Rune 自有：双向拼接、回退不重、
            // 准周期内容兜底）
            let plan = tracker.advance(byRows: displacement)
            switch plan {
            case .unchanged:
                return .unchanged

            case .rollback:
                fixedBandsLocked = true
                acceptedFixedBands = true
                self.tracker = tracker
                self.previousImage = nextImage
                adoptFeatureFrame(featureFrame, image: nextImage, content: currentContent)
                learnStationaryRegions(previous: previousContent, current: currentContent)
                rememberAcceptedScroll(displacement, grayHeight: coarseGrayHeight, fullHeight: currentContent.height)
                return .rolledBack

            case .lostOverlap:
                return .mismatch

            case .appendBottom(let rows, let frameRows),
                 .prependTop(let rows, let frameRows):
                guard stitchedHeight + rows <= 100_000 else {
                    statusMessage = "长图已达到 100000 像素，正在生成当前内容"
                    self.tracker = tracker
                    return .limitReached
                }
                let isPrepend = {
                    if case .prependTop = plan { return true }
                    return false
                }()
                guard let crop = currentContent.cropping(to: CGRect(
                    x: 0,
                    y: frameRows.lowerBound,
                    width: currentContent.width,
                    height: rows
                )) else { return .failed }

                let fullFrameRows = Self.grayRowVectors(currentGray)
                let grayStart = max(0, min(currentGray.height, Int((
                    Double(frameRows.lowerBound) / Double(currentContent.height)
                        * Double(currentGray.height)
                ).rounded(.down))))
                let grayEnd = max(grayStart, min(currentGray.height, Int((
                    Double(frameRows.upperBound) / Double(currentContent.height)
                        * Double(currentGray.height)
                ).rounded(.up))))
                let newRows = Array(fullFrameRows[grayStart..<grayEnd])
                let insertion: ScrollDuplicateGuard.Insertion = isPrepend ? .prepend : .append
                let boundary = isPrepend ? stitchHeadRows : stitchTailRows
                let evidence = ScrollDuplicateGuard.measureRepetition(
                    newRows: newRows,
                    boundaryRows: boundary,
                    insertion: insertion
                )
                let mean: Double = evidence?.meanDifference ?? -1
                let verbatim: Double = evidence?.verbatimRowRatio ?? -1
                let shorter: Bool = evidence?.hasShorterMatch ?? false
                let shorterVerbatim: Double = evidence?.shorterMatchVerbatimRowRatio ?? -1
                profiler.lap("guardMeasure")
                Self.logger.debug(
                    "Strip repetition rows=\(rows, privacy: .public) prepend=\(isPrepend, privacy: .public) mean=\(mean, privacy: .public) verbatim=\(verbatim, privacy: .public) shorterMatch=\(shorter, privacy: .public) shorterVerbatim=\(shorterVerbatim, privacy: .public)"
                )
                if ScrollDuplicateGuard.isDuplicate(
                    newRows: newRows,
                    boundaryRows: boundary,
                    insertion: insertion
                ) {
                    Self.logger.notice(
                        "Duplicate strip rejected rows=\(rows, privacy: .public) prepend=\(isPrepend, privacy: .public) mean=\(mean, privacy: .public) verbatim=\(verbatim, privacy: .public) shorterMatch=\(shorter, privacy: .public) shorterVerbatim=\(shorterVerbatim, privacy: .public)"
                    )
                    if viaSmallStep {
                        // 页尾那几行是空白边距，闸门认为和已拼的尾部重复：不拼也不算失配，
                        // 这个锚点不再重试，照常走到底确认。
                        smallStepBlocked = true
                        pendingSmallStep = nil
                        return .unchanged
                    }
                    return .duplicateRejected
                }
                profiler.lap("guardCheck")

                fixedBandsLocked = true
                acceptedFixedBands = true
                self.tracker = tracker
                if isPrepend {
                    segments.insert(crop, at: 0)
                    stitchHeadRows.insert(contentsOf: newRows, at: 0)
                    if stitchHeadRows.count > 600 {
                        stitchHeadRows.removeLast(stitchHeadRows.count - 600)
                    }
                } else {
                    segments.append(crop)
                    stitchTailRows.append(contentsOf: newRows)
                    if stitchTailRows.count > 600 {
                        stitchTailRows.removeFirst(stitchTailRows.count - 600)
                    }
                }
                self.previousImage = nextImage
                adoptFeatureFrame(featureFrame, image: nextImage, content: currentContent)
                learnStationaryRegions(previous: previousContent, current: currentContent)
                rememberAcceptedScroll(displacement, grayHeight: coarseGrayHeight, fullHeight: currentContent.height)
                lastFeatureRows = displacement
                pageEndStepAppended = viaSmallStep
                profiler.lap("learn")
                lastCaptureFailureDescription = nil
                capturedFrameCount += 1
                stitchedHeight += rows
                updateLivePreview()
                profiler.lap("preview")
                #if DEBUG
                Self.logger.debug("Step profile \(profiler.summary, privacy: .public)")
                #endif
                statusMessage = (mode == .automatic ? "自动滚动" : "手动滚动")
                    + "：已拼接 \(capturedFrameCount) 段"
                Self.logger.debug(
                    "Stitched \(isPrepend ? "top" : "bottom", privacy: .public) rows=\(rows, privacy: .public) frames=\(self.capturedFrameCount, privacy: .public)"
                )
                return isPrepend ? .prepended : .appended
            }
        } catch {
            let description = String(describing: error)
            if description != lastCaptureFailureDescription {
                Self.logger.error("Frame capture failed: \(description, privacy: .public)")
                lastCaptureFailureDescription = description
            }
            return .failed
        }
    }

    // MARK: - 快路：发完滚轮直接抓帧

    /// 重叠区分差小于这个值就算「画面已经干净地落到终点」，不必再等停稳。
    /// （测试页上实测每拍都是 0.000；动画中途的帧要么对不齐、要么位移不够一拍。）
    private static let featureCleanResidual: Double = 4

    /// 飞书同款取帧方式：发完滚轮就连续抓帧，每一帧都交给特征引擎。
    ///
    /// - 画面和上一张被接受的帧逐像素相同 → 页面还没响应，起步窗口内接着等；
    ///   窗口过了还一样就是真没动（到底了），交给上层走到底确认。
    /// - 特征引擎给出可信位移、重叠区逐像素对得上、位移在一拍的合理范围内 → 直接拼。
    /// - 其余（动画中途位移不够一拍、越界、对不齐、特征点不够）→ 退回稳定门。
    private func optimisticCapture(
        targetRect: CGRect,
        previousImage: CGImage,
        allowWhileFinishing: Bool
    ) async -> FrameCaptureResult {
        func stillRunning() -> Bool {
            allowWhileFinishing
                ? isFinishing
                : (isActive && !isFinishing && !Task.isCancelled)
        }
        func settled() async -> FrameCaptureResult {
            let frame = await captureSettledFrame(previous: previousImage)
            return await captureNextFrame(stabilized: frame, allowWhileFinishing: allowWhileFinishing)
        }
        // 这一拍要知道「滚了多远」才能判断画面是否到位；没有账可查就走稳定门。
        guard mode == .automatic, automaticCommandedPointsSinceAnchor > 0,
              let previousContent = contentImage(previousImage),
              let reference = featureReferenceFrame(
                  previousImage: previousImage, previousContent: previousContent
              ) else {
            return await settled()
        }
        let commandedFullRows = max(1, Int((CGFloat(automaticCommandedPointsSinceAnchor) * scaleFactor).rounded()))
        let minimumNewRows = max(12, commandedFullRows / 3)
        let maximumRows = max(3, Int((Double(commandedFullRows) * 1.8).rounded(.up)))
        let started = ContinuousClock.now
        var waitMilliseconds = 20
        var attempts = 0
        while !Task.isCancelled {
            guard let frame = try? await engine.capture(.region(targetRect)).image,
                  stillRunning() else { break }
            attempts += 1
            guard let currentContent = contentImage(frame) else { break }
            let measurement = await featureMeasure(
                reference: reference, currentContent: currentContent, expectedRows: commandedFullRows
            )
            guard stillRunning() else { return .failed }
            switch measurement {
            case .moved(let current, let report):
                Self.logger.debug(
                    "Optimistic probe attempts=\(attempts, privacy: .public) ms=\(Self.milliseconds(started.duration(to: .now)), privacy: .public) rows=\(report.rows ?? 0, privacy: .public) residual=\(report.residual, privacy: .public) matches=\(report.matches, privacy: .public)"
                )
                if let rows = report.rows, rows > 0, rows >= minimumNewRows,
                   rows <= maximumRows, report.residual <= Self.featureCleanResidual {
                    return await captureNextFrame(
                        stabilized: frame,
                        allowWhileFinishing: allowWhileFinishing,
                        featureHint: (reference: reference, frame: current, report: report)
                    )
                }
                return await settled()
            case .unchanged:
                if started.duration(to: .now)
                    < (unchangedRounds == 0 ? Self.automaticScrollStartWindow : Self.automaticScrollRepeatWindow) {
                    try? await Task.sleep(for: .milliseconds(waitMilliseconds))
                    waitMilliseconds = min(waitMilliseconds * 3 / 2, 60)
                    continue
                }
                Self.logger.debug(
                    "Optimistic probe unchanged attempts=\(attempts, privacy: .public) ms=\(Self.milliseconds(started.duration(to: .now)), privacy: .public)"
                )
                return await captureNextFrame(stabilized: frame, allowWhileFinishing: allowWhileFinishing)
            case .inconclusive:
                return await settled()
            }
        }
        return .failed
    }

    // MARK: - 特征引擎（飞书同款）

    private enum FeatureMeasurement: Sendable {
        case unchanged
        case moved(frame: ScrollFeatureStitcher.Frame, report: ScrollFeatureStitcher.Report)
        case inconclusive
    }

    /// 特征引擎的参考帧：上一张被接受的画面及其特征点。`featureAnchor` 记着它是
    /// 从哪张原始帧、哪种裁切建出来的——对得上就直接复用，省掉一次找特征点。
    private func featureReferenceFrame(
        previousImage: CGImage,
        previousContent: CGImage
    ) -> ScrollFeatureStitcher.Frame? {
        if let anchor = featureAnchor, anchor.image === previousImage,
           anchor.content.width == previousContent.width,
           anchor.content.height == previousContent.height {
            return anchor.frame
        }
        guard let frame = featureStitcher.makeFrame(from: previousContent) else { return nil }
        featureAnchor = (previousImage, previousContent, frame)
        return frame
    }

    /// 页尾半步是否已经停稳：同一个位移（±2 行）从第一次看到起持续了 0.7 秒。
    private func smallStepHasSettled(rows: Int) -> Bool {
        let now = ContinuousClock.now
        if let pending = pendingSmallStep, abs(pending.rows - rows) <= 2 {
            return pending.firstSeen.duration(to: now) >= .milliseconds(700)
        }
        pendingSmallStep = (rows, now)
        return false
    }

    /// 当前帧被接受后升为参考帧（特征点已经算好，不必重来）。
    private func adoptFeatureFrame(
        _ frame: ScrollFeatureStitcher.Frame?,
        image: CGImage,
        content: CGImage
    ) {
        pendingSmallStep = nil
        smallStepBlocked = false
        if let frame {
            featureAnchor = (image, content, frame)
        } else {
            featureAnchor = nil
        }
    }

    /// 当前帧与参考帧比对。找特征点和配对放到后台线程，不卡界面。
    private func featureMeasure(
        reference: ScrollFeatureStitcher.Frame,
        currentContent: CGImage,
        expectedRows: Int
    ) async -> FeatureMeasurement {
        let stitcher = featureStitcher
        let logger = Self.logger
        return await Task.detached(priority: .userInitiated) { () -> FeatureMeasurement in
            // 便宜的一步先做：只比像素，画面没动（页面还没响应、或只有动图在变）就不找特征点。
            if let exact = stitcher.exactGray(currentContent),
               stitcher.looksUnchanged(reference: reference, currentExact: exact) {
                return .unchanged
            }
            guard let frame = stitcher.makeFrame(from: currentContent) else { return .inconclusive }
            let report = stitcher.match(reference: reference, current: frame, expectedRows: expectedRows)
            // 候选位移逐个打出来（行数/配对数/复核分），失配时不用猜引擎为什么选了那一个。
            let candidates = report.candidates
                .map { "\($0.rows):\($0.matches):\(String(format: "%.1f", $0.residual))/\($0.informativeTiles)" }
                .joined(separator: " ")
            logger.debug(
                "Feature match outcome=\(String(describing: report.outcome), privacy: .public) matches=\(report.matches, privacy: .public) keypoints=\(report.keypoints, privacy: .public) residual=\(String(format: "%.2f", report.residual), privacy: .public) cost=\(Int(report.costMilliseconds)) expected=\(expectedRows) tiles=\(report.informativeTiles) candidates=\(candidates, privacy: .public)"
            )
            switch report.outcome {
            case .moved:
                return .moved(frame: frame, report: report)
            case .unchanged:
                return .unchanged
            default:
                return .inconclusive
            }
        }.value
    }

    // MARK: - 旧引擎（后备）：逐行比像素投票 + Vision 配准 + 仲裁

    private func legacyEstimate(
        previousImage: CGImage,
        previousContent: CGImage,
        currentImage: CGImage,
        currentContent: CGImage,
        guidedByPendingCommand: Bool
    ) -> DisplacementEstimate {
        var estimate = DisplacementEstimate()
        guard let previousFullGray = Self.grayscale(previousImage),
              let currentFullGray = Self.grayscale(currentImage) else { return estimate }
        // 文档在视口下方增长时，正文主体没动；可能只有底缘
        // 露出新卡片的一小条，也可能只有右侧滚动条改变。
        // 仅这种失配才允许“到底确认”补滚。
        lastMismatchHadStationaryBody = Self.bodyIsStationaryIgnoringBorders(
            previous: previousFullGray,
            current: currentFullGray
        )

        // 粗尺度（192 宽）覆盖面大、速度快；细尺度（480 宽）量化误差小。
        // 两级配合用：粗解找不到重叠时由细尺度整体重找，粗解有解时由细尺度
        // 窄窗精修。位移一律以**细尺度行**表达，下游换算统一用细尺度行高。
        guard let previousCoarseGray = Self.grayscale(previousContent, width: Self.coarseGrayWidth),
              let currentCoarseGray = Self.grayscale(currentContent, width: Self.coarseGrayWidth),
              let previousGray = Self.grayscale(previousContent, width: Self.fineGrayWidth),
              let currentGray = Self.grayscale(currentContent, width: Self.fineGrayWidth) else {
            return estimate
        }

        // 两套方法独立测量位移。重复卡片能让图像配准锁到另一个周期，
        // 所以即便它给出了数字，也要用灰度分区投票及重叠区得分核对。
        let visionRows = visionNewContentRows(previous: previousContent, current: currentContent)
        estimate.visionRows = visionRows
        let commandedPoints = automaticCommandedPointsSinceAnchor > 0
            ? automaticCommandedPointsSinceAnchor : automaticScrollStep
        let commandedGrayRows = max(2, Int((
            CGFloat(commandedPoints) * scaleFactor
                / CGFloat(currentContent.height)
                * CGFloat(currentCoarseGray.height)
        ).rounded()))
        let preferredOffset = mode == .automatic || guidedByPendingCommand
            ? (automaticCommandedPointsSinceAnchor > 0
                ? commandedGrayRows : lastSampledScrollRows ?? commandedGrayRows)
                : nil
        // 引导范围：自动滚动按指令距离的 1.8 倍封顶；刚接管的那一帧还叠加了
        // 用户自己滚的那一下，距离不可知，放宽到画面高度的 85%。
        let maximumAutomaticGrayRows = mode == .automatic
            ? min(currentGray.height - 1, max(3, Int((Double(commandedGrayRows) * 1.8).rounded(.up))))
            : (guidedByPendingCommand
                ? min(currentGray.height - 1, Int(Double(currentGray.height) * 0.85))
                : nil)
        if let maximumAutomaticGrayRows {
            // 上限是**粗尺度行**（两级检测的输入口径），换算回全分辨率
            // 必须用粗尺度行高；误用细尺度行高会把上限压掉一半。
            estimate.maximumRows = Int((
                Double(maximumAutomaticGrayRows) / Double(currentCoarseGray.height)
                    * Double(currentContent.height)
            ).rounded(.up))
        }
        let grayMatch = ScrollOverlapDetector.detectScrollTwoScale(
            coarsePrevious: ScrollGrayFrame(
                pixels: previousCoarseGray.pixels,
                width: previousCoarseGray.width,
                height: previousCoarseGray.height
            ),
            coarseCurrent: ScrollGrayFrame(
                pixels: currentCoarseGray.pixels,
                width: currentCoarseGray.width,
                height: currentCoarseGray.height
            ),
            finePrevious: ScrollGrayFrame(
                pixels: previousGray.pixels,
                width: previousGray.width,
                height: previousGray.height
            ),
            fineCurrent: ScrollGrayFrame(
                pixels: currentGray.pixels,
                width: currentGray.width,
                height: currentGray.height
            ),
            preferredOffset: preferredOffset,
            preferredDirection: mode == .automatic ? (lastScrollDirection ?? .down) : nil,
            maximumOffset: maximumAutomaticGrayRows
        )
        let visionScore: Double? = visionRows.flatMap { rows in
            let grayRows = max(1, Int((
                Double(abs(rows)) / Double(currentContent.height)
                    * Double(currentGray.height)
            ).rounded()))
            return ScrollOverlapDetector.scoreOffset(
                previous: previousGray.pixels,
                current: currentGray.pixels,
                width: previousGray.width,
                height: previousGray.height,
                offsetRows: grayRows,
                direction: rows >= 0 ? .down : .up
            )
        }
        #if DEBUG
        // 仲裁诊断：两路证据分歧时，把各自假设的重叠区得分（越小越可信）
        // 一起打出来，用来校准分歧规则，而不是凭一两次现象拍脑袋。
        if let visionRows, let grayMatch, grayMatch.offsetRows > 0 {
            let voteFull = max(1, Int((
                Double(grayMatch.offsetRows) / Double(currentGray.height)
                    * Double(currentContent.height)
            ).rounded())) * (grayMatch.direction == .down ? 1 : -1)
            let agreement = max(6, currentContent.height * 6 / 100)
            if (voteFull > 0) != (visionRows > 0)
                || abs(abs(voteFull) - abs(visionRows)) > agreement {
                func hypothesisScore(_ candidate: Int) -> Double {
                    let rows = max(1, Int((
                        Double(abs(candidate)) / Double(currentContent.height)
                            * Double(currentGray.height)
                    ).rounded()))
                    return ScrollOverlapDetector.scoreOffset(
                        previous: previousGray.pixels,
                        current: currentGray.pixels,
                        width: previousGray.width,
                        height: previousGray.height,
                        offsetRows: rows,
                        direction: candidate > 0 ? .down : .up
                    ) ?? -1
                }
                Self.logger.debug(
                    "Arbitration disagreement vision=\(visionRows, privacy: .public) visionScore=\(visionScore ?? -1, privacy: .public) vote=\(voteFull, privacy: .public) voteScore=\(grayMatch.score, privacy: .public) voteOverlap=\(hypothesisScore(voteFull), privacy: .public) visionOverlap=\(hypothesisScore(visionRows), privacy: .public)"
                )
            }
        }
        #endif
        let resolvedDisplacement = ScrollDisplacementResolver.resolve(
            visionRows: visionRows,
            grayMatch: grayMatch,
            visionHypothesisScore: visionScore,
            grayHeight: currentGray.height,
            fullHeight: currentContent.height
        )
        if let resolvedDisplacement {
            estimate.rows = resolvedDisplacement
            return estimate
        }
        guard let recovered = recoverDisplacementFromStitchedTail(
            previousGray: previousGray,
            currentGray: currentGray,
            currentContent: currentContent
        ) else {
            Self.logger.notice(
                "Conflicting scroll evidence vision=\(visionRows ?? 0, privacy: .public) gray=\(grayMatch?.offsetRows ?? -1, privacy: .public) score=\(visionScore ?? -1, privacy: .public)"
            )
            return estimate
        }
        // 相邻帧证据冲突：先试长图尾部重锚（上一帧可能只是被
        // 动画/惯性弄脏），救得回来就不进入失配流程。
        Self.logger.notice(
            "Recovered displacement from stitched tail rows=\(recovered, privacy: .public)"
        )
        if recovered == 0 {
            // 画面其实没动，只是上一锚帧脏了：换上干净帧再走未变流程。
            estimate.anchorWasDirty = true
            return estimate
        }
        estimate.rows = recovered
        estimate.recoveredFromTail = true
        return estimate
    }

    private func rememberAcceptedScroll(_ rows: Int, grayHeight: Int, fullHeight: Int) {
        lastScrollDirection = rows > 0 ? .down : .up
        lastSampledScrollRows = max(1, Int((
            Double(abs(rows)) / Double(fullHeight) * Double(grayHeight)
        ).rounded()))
    }

    /// 只从真正通过重叠校验且进入区间跟踪的帧学习固定区域。若在首帧
    /// 尚未滚动时就锁定滚动条状态，之后的滚动条永远不会再被识别。
    private func learnStationaryRegions(previous: CGImage, current: CGImage) {
        if !scrollbarDetected {
            detectScrollbar(previous: previous, current: current)
        }
        if !stickyHeaderDetectionDone {
            detectStickyHeader(previous: previous, current: current)
        }
    }

    // MARK: - 失配自愈（长图尾部重锚，思想源自 ShareX 与成品比对的公开思路）

    /// 相邻帧配准失败时的兜底：把「上一锚帧」和「当前帧」分别对齐到已拼接
    /// 长图的尾部，取两个锚点之差作为位移。
    ///
    /// 原理：尾部像素来自已通过校验的拼接结果，干净且稳定。若当前帧顶部仍
    /// 与尾部强重叠，说明两帧之间的内容并没有漏——只是上一帧被动画/惯性/
    /// 懒加载弄脏而无法配准。此时以尾部为中介重新测位移，可零损失续接；
    /// 若真的跳过了内容，当前帧顶行对不上尾部，锚定自然失败、维持原失配
    /// 流程，不会错接。返回 nil 表示救不回来。
    private func recoverDisplacementFromStitchedTail(
        previousGray: GrayImage,
        currentGray: GrayImage,
        currentContent: CGImage
    ) -> Int? {
        guard stitchTailRows.count >= 24,
              previousGray.width == currentGray.width,
              previousGray.width > 0 else { return nil }

        // 尾部缓存是"每行 24 个采样"的行向量，当前帧也必须用同一套采样口径
        // 才能直接比对——早前这里拿行向量去比原始像素行，长度校验直接失败，
        // 整条自愈路径静默失效。
        let tailHeight = stitchTailRows.count
        let previousRows = Self.grayRowVectors(previousGray)
        let currentRows = Self.grayRowVectors(currentGray)
        guard tailHeight >= 24, !previousRows.isEmpty, !currentRows.isEmpty else { return nil }

        let minimumOverlap = max(16, currentGray.height / 6)
        // 上一锚帧按构造就是长图末尾几行的来源，锚点必须又准又稳；
        // 当前帧用与常规拼接一致的 18 分门槛。
        guard let previousAnchor = ScrollOverlapDetector.detectTailAnchor(
            tailRows: stitchTailRows,
            currentRows: previousRows,
            minimumOverlap: minimumOverlap,
            maximumDifference: 10
        ), let currentAnchor = ScrollOverlapDetector.detectTailAnchor(
            tailRows: stitchTailRows,
            currentRows: currentRows,
            minimumOverlap: minimumOverlap,
            maximumDifference: 18
        ) else { return nil }

        // 灰度行差 → 全分辨率内容行差（与常规位移同一量纲，
        // tracker.advance 的语义保持不变）。
        let grayToFull = CGFloat(currentContent.height) / CGFloat(max(currentGray.height, 1))
        let displacement = Int((CGFloat(currentAnchor.anchorRow - previousAnchor.anchorRow) * grayToFull).rounded())
        guard abs(displacement) < currentContent.height else { return nil }
        return displacement
    }

    // MARK: - 位移测量（配准部分移植自 capcap，MIT）

    /// Vision 配准测两帧间的有符号新内容行数（正 = 向下滚动露出底部新内容，
    /// 负 = 向上滚动露出顶部新内容，0 = 未动，nil = 配准不可用）。
    ///
    /// 与旧实现的区别（capcap 的关键改进）：喂给 Vision 的是**几乎整帧**
    /// 的证据，只裁掉"检测出来"的右侧滚动条列与顶部吸顶行——固定 UI 不再
    /// 把配准结果拉向折中值；两帧裁同一区域，ty 仍落在原帧坐标系。
    private func visionNewContentRows(previous: CGImage, current: CGImage) -> Int? {
        let width = min(previous.width, current.width)
        let height = min(previous.height, current.height)
        guard width >= 80, height >= 80 else { return nil }

        let cropWidth = max(0, width - scrollbarWidthPx)
        let cropY = stickyHeaderDetectionDone ? min(stickyHeaderPx, height / 5) : 0
        let cropHeight = height - cropY
        var visionPrevious = previous
        var visionCurrent = current
        if cropWidth >= 50, cropHeight >= 50, scrollbarWidthPx > 0 || cropY > 0 {
            let cropRect = CGRect(x: 0, y: cropY, width: cropWidth, height: cropHeight)
            visionPrevious = previous.cropping(to: cropRect) ?? previous
            visionCurrent = current.cropping(to: cropRect) ?? current
        }

        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: visionPrevious)
        let handler = VNImageRequestHandler(cgImage: visionCurrent, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first
                  as? VNImageTranslationAlignmentObservation else {
            return nil
        }

        let translation = observation.alignmentTransform.ty
        guard translation.isFinite else { return nil }
        let rows = Int(translation.rounded())

        return rows
    }

    /// capcap 式滚动条检测：从最右列向左扫，找出两帧间持续变化、且变化区
    /// 之外归于安静的列带 = 滚动条滑块。要求"动→静"边界成立才采信，避免
    /// 把右侧恰好是动画的内容当成滚动条。
    private func detectScrollbar(previous: CGImage, current: CGImage) {
        let edgeWidth = 64
        guard let previousStrip = Self.grayEdgeStrip(image: previous, edgeWidth: edgeWidth),
              let currentStrip = Self.grayEdgeStrip(image: current, edgeWidth: edgeWidth),
              previousStrip.width == currentStrip.width,
              previousStrip.height == currentStrip.height else { return }
        let width = previousStrip.width
        let height = previousStrip.height
        guard width > 20, height > 40 else { return }
        scrollbarDetected = true

        let maxScan = min(50, width / 2)
        let sampleStart = height / 5
        let sampleEnd = (height * 4) / 5
        let sampleStep = max(1, (sampleEnd - sampleStart) / 30)

        var detectedWidth = 0
        var sawQuietAfterMoving = false
        for offset in 0..<maxScan {
            let column = width - 1 - offset
            var totalDiff = 0
            var samples = 0
            var row = sampleStart
            while row < sampleEnd {
                totalDiff += abs(
                    Int(previousStrip.pixels[row * width + column])
                        - Int(currentStrip.pixels[row * width + column])
                )
                samples += 1
                row += sampleStep
            }
            guard samples > 0 else { continue }
            let average = totalDiff / samples
            if average > 4 {
                detectedWidth = offset + 1
            } else if detectedWidth > 0 {
                sawQuietAfterMoving = true
                break
            }
        }
        if sawQuietAfterMoving, detectedWidth >= 3, detectedWidth <= 40 {
            scrollbarWidthPx = detectedWidth + 4
        }
    }

    /// capcap 式吸顶检测：自上而下找第一行真正变化的内容，其上完全相同的
    /// 行数 = 吸顶区域。两次采样一致才锁定；<10 行或 >60% 帧高都不采信。
    private func detectStickyHeader(previous: CGImage, current: CGImage) {
        guard let previousGray = Self.grayscale(previous),
              let currentGray = Self.grayscale(current),
              previousGray.height == currentGray.height,
              previousGray.height > 40 else {
            stickyHeaderDetectionDone = true
            return
        }
        let grayHeight = previousGray.height
        let grayScale = CGFloat(previous.height) / CGFloat(grayHeight)
        let columnStart = previousGray.width / 10
        let columnEnd = (previousGray.width * 9) / 10
        let columnStep = max(1, (columnEnd - columnStart) / 20)

        var firstMovingRow = -1
        for row in 0..<grayHeight {
            var totalDiff = 0
            var samples = 0
            var column = columnStart
            while column <= columnEnd {
                totalDiff += abs(
                    Int(previousGray.pixels[row * previousGray.width + column])
                        - Int(currentGray.pixels[row * previousGray.width + column])
                )
                samples += 1
                column += columnStep
            }
            guard samples > 0 else { continue }
            if totalDiff / samples > 5 {
                firstMovingRow = row
                break
            }
        }

        guard firstMovingRow >= 0 else {
            // 整帧都没动：还轮不到做判断，等下一个有运动的帧对
            return
        }

        let frozenRows = Int(CGFloat(firstMovingRow) * grayScale)
        let maxPlausibleHeader = (previous.height * 6) / 10
        stickyHeaderSamplesTaken += 1

        if frozenRows < 10 {
            stickyHeaderPx = 0
            stickyHeaderDetectionDone = true
        } else if frozenRows > maxPlausibleHeader {
            stickyHeaderPx = 0
            stickyHeaderDetectionDone = true
        } else if stickyHeaderSamplesTaken == 1 {
            stickyHeaderPx = frozenRows
        } else if abs(frozenRows - stickyHeaderPx) <= Int(grayScale * 5) {
            stickyHeaderPx = min(stickyHeaderPx, frozenRows)
            stickyHeaderDetectionDone = true
        } else {
            stickyHeaderPx = 0
            stickyHeaderDetectionDone = true
        }
    }

    private var targetRectCenter: CGPoint? {
        targetRect.map { CGPoint(x: $0.midX, y: $0.midY) }
    }

    private var automaticCaptureInstruction: String {
        "自动向下滚动中；滚一下滚轮或挪动鼠标即可接管，Esc 或“完成”收尾"
    }

    private var manualCaptureInstruction: String {
        let finish = accessibilityTrusted ? "Esc 或“完成”收尾" : "点“完成”收尾"
        guard !accessibilityTrusted, targetProcessID != nil else {
            return "手动滚动：上下滚动均可；\(finish)"
        }
        return "未授权辅助功能，暂为手动滚动；点“授权自动滚动”开通自动，\(finish)"
    }

    private var manualReadyInstruction: String {
        if targetProcessID == nil {
            return "点击“开始滚动”，随后在选区内上下滚动"
        }
        if !accessibilityTrusted {
            return "点击“开始滚动”后在选区内手动滚动；点“授权自动滚动”可开通自动滚动"
        }
        return "点击“开始滚动”，随后在选区内上下滚动"
    }

    private func activateTargetApplication() {
        guard let targetProcessID,
              let application = NSRunningApplication(processIdentifier: targetProcessID) else { return }
        // 目标应用本来就在前台（选区和确认台全程没抢前台）就什么都不做：
        // 重新激活会把它所有窗口重排一遍，顺带收掉用户开着的菜单、浮窗，
        // 长图就滚不到它们。只有 Rune 自己占着前台时才需要把目标请回来。
        // "在不在前台"以系统认的前台进程为准：选区浮层是不激活应用的面板，
        // 面板拿着键盘焦点时 Rune 自己也读作 active，光看 isActive 会误判。
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetProcessID
        guard !isFrontmost, !application.isActive else { return }
        application.activate(options: [.activateAllWindows])
    }

    /// 自动滚动期间每拍先看一眼：鼠标还在“锚区”里吗？
    ///
    /// 锚区 = 以选区中心为中心、每边最多 `automaticCursorAnchorRadius` 长、
    /// 且不超出选区的矩形。落在里面就继续滚：手抖、触控板误触、点完按钮
    /// 手还没停稳，都不该把刚点开的自动滚动打断；滚轮事件每拍都把光标
    /// 按回中心，偏一点也不影响投递。挪出锚区 = 想去点别的地方（「完成」
    /// 「暂停」都在选区外，或离中心足够远），必须先停手，否则鼠标会被
    /// 反复拽回中心，连按钮都点不到。
    private func automaticCursorLeftAnchor() -> Bool {
        guard let center = targetRectCenter, let targetRect else { return false }
        if let automaticCursorGraceUntil, Date() < automaticCursorGraceUntil { return false }
        guard let location = CGEvent(source: nil)?.location else { return false }
        let halfWidth = min(Self.automaticCursorAnchorRadius, targetRect.width / 2)
        let halfHeight = min(Self.automaticCursorAnchorRadius, targetRect.height / 2)
        return abs(location.x - center.x) > halfWidth || abs(location.y - center.y) > halfHeight
    }

    private func prepareAutomaticCursor() {
        guard let center = targetRectCenter else { return }
        if originalCursorLocation == nil {
            originalCursorLocation = CGEvent(source: nil)?.location
        }
        CGWarpMouseCursorPosition(center)
        if let displayID, CGDisplayHideCursor(displayID) == .success {
            cursorHiddenOnDisplay = displayID
        }
        // 刚把光标按到选区中心：用户点完按钮手还在动很常见，给一小段宽限期，
        // 否则下一拍就会把这点抖动当成“鼠标挪开了”而立刻停手。
        automaticCursorGraceUntil = Date().addingTimeInterval(Self.automaticCursorGraceInterval)
    }

    /// `restorePosition`：自动模式把光标挪走过，收尾时放回原处。用户主动接管
    /// （滚轮、挪鼠标）时不放回——鼠标此刻就在用户手里，弹走只会碍事。
    private func restoreAutomaticCursor(restorePosition: Bool = true) {
        if restorePosition, let originalCursorLocation {
            CGWarpMouseCursorPosition(originalCursorLocation)
        }
        if let cursorHiddenOnDisplay {
            CGDisplayShowCursor(cursorHiddenOnDisplay)
        }
        originalCursorLocation = nil
        cursorHiddenOnDisplay = nil
        automaticCursorGraceUntil = nil
    }

    /// 飞书同款：自动滚动期间监听用户自己的滚轮。Rune 注入的事件带进程号和
    /// 随机标记；再保险一道“发出后 0.2 秒内一律当回声”，三道一起把它筛掉。
    private func installScrollTakeoverMonitor() {
        removeScrollTakeoverMonitor()
        let ownUserData = automaticScrollUserData
        let ownProcessID = Int64(ProcessInfo.processInfo.processIdentifier)
        scrollTakeoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let cgEvent = event.cgEvent
            let sourceProcessID = cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? 0
            let userData = cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
            let isContinuous = (cgEvent?.getIntegerValueField(.scrollWheelEventIsContinuous) ?? 0) != 0
            let wheel1 = cgEvent?.getIntegerValueField(.scrollWheelEventDeltaAxis1) ?? 0
            if sourceProcessID == ownProcessID || userData == ownUserData { return }
            Task { @MainActor in
                self?.handleUserScrollInput(wheel1: wheel1, isContinuous: isContinuous)
            }
        }
    }

    private func removeScrollTakeoverMonitor() {
        if let scrollTakeoverMonitor { NSEvent.removeMonitor(scrollTakeoverMonitor) }
        scrollTakeoverMonitor = nil
    }

    /// `wheel1` / `isContinuous` 是用户滚轮事件的原始数值。Rune 自己发的是
    /// “像素单位、一拍固定点数”的非连续事件，回声窗口只拦这种一模一样的：
    /// 真实滚轮（行单位）或触控板（连续事件）哪怕紧跟在自己那一拍后面，
    /// 也不会被当成回声吞掉——否则拍子越快，用户的滚动越容易被忽略。
    private func handleUserScrollInput(wheel1: Int64, isContinuous: Bool) {
        guard mode == .automatic, isActive, !isFinishing else { return }
        if let lastAutomaticScrollPostedAt, let lastPostedWheel1 = lastAutomaticScrollWheel1,
           Date().timeIntervalSince(lastAutomaticScrollPostedAt) < Self.automaticScrollEchoWindow,
           !isContinuous, wheel1 == lastPostedWheel1 {
            return
        }
        Self.logger.notice("User scroll input took over automatic scrolling")
        handScrollingBackToUser(reason: "检测到手动滚动，自动滚动已停止；点“自动滚动”可恢复")
    }

    /// 用户接管：停自动滚动、交还控制权，鼠标留在原地。最后一拍已发出的滚轮
    /// 故意不在这里核销——留给手动模式的第一帧按指令距离引导配准
    /// （见 captureNextFrame 的 guidedByPendingCommand）。
    private func handScrollingBackToUser(reason: String) {
        mode = .manual
        isPaused = false
        unchangedRounds = 0
        mismatchRounds = 0
        endVerificationAttempted = false
        removeScrollTakeoverMonitor()
        restoreAutomaticCursor(restorePosition: false)
        statusMessage = reason
    }

    private func postAutomaticScroll(multiplier: Int32 = 1, step: Int32? = nil) {
        guard let center = targetRectCenter else { return }
        guard let event = CGEvent(
            scrollWheelEvent2Source: automaticScrollSource,
            units: .pixel,
            wheelCount: 1,
            wheel1: -(step ?? automaticScrollStep) * multiplier,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        event.location = center
        // 滚轮事件不能用 postToPid：Chromium / Electron 的滚动区域不会处理
        // 这种进程定向事件，界面会显示“自动滚动中”但页面位置始终不变。
        // 目标应用已在开始和恢复时激活，光标也已锁到选区中心，因此从 HID
        // 事件流投递，和真实触控板/鼠标滚动的命中路径一致。
        // 实测：事件上的 location 就是最终落点——投递的同时光标也会被移到那里。
        event.post(tap: .cghidEventTap)
        lastAutomaticScrollPostedAt = Date()
        let postedPoints = (step ?? automaticScrollStep) * multiplier
        lastAutomaticScrollWheel1 = -Int64(postedPoints)
        automaticCommandedPointsSinceAnchor = min(
            Int32.max - postedPoints,
            automaticCommandedPointsSinceAnchor
        ) + postedPoints
    }

    private func switchToManual(reason: String) {
        mode = .manual
        automaticCommandedPointsSinceAnchor = 0
        unchangedRounds = 0
        mismatchRounds = 0
        removeScrollTakeoverMonitor()
        restoreAutomaticCursor()
        activateTargetApplication()
        statusMessage = reason
    }

    private struct GrayImage {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    /// 一拍耗时的分项记录。正式包里 `lap` 是空操作，不产生任何开销。
    private struct StepProfiler {
        private var mark = ContinuousClock.now
        private var laps: [String] = []
        mutating func lap(_ name: String) {
            #if DEBUG
            let now = ContinuousClock.now
            let parts = mark.duration(to: now).components
            laps.append("\(name)=\(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)")
            mark = now
            #endif
        }
        var summary: String { laps.joined(separator: " ") }
    }

    private static func bodyIsStationaryIgnoringBorders(
        previous: GrayImage,
        current: GrayImage
    ) -> Bool {
        guard previous.width == current.width,
              previous.height == current.height else { return false }
        let width = previous.width
        let contentWidth = width - max(8, width / 16)
        // 原始帧实测：延迟卡片只在底栏上方 36px 窄带露出，正文没位移。
        // 跳过底部 8% 与右缘滚动条，同时仍检查约 90% 的主体内容。
        let contentHeight = previous.height - max(8, previous.height / 12)
        guard contentWidth > 0, contentHeight > 0 else { return false }
        let allowedChangedPixels = max(4, contentWidth * contentHeight / 2_000)
        var changedPixels = 0
        for row in 0..<contentHeight {
            let rowOffset = row * width
            for column in 0..<contentWidth {
                let index = rowOffset + column
                if abs(Int(previous.pixels[index]) - Int(current.pixels[index])) > 3 {
                    changedPixels += 1
                    if changedPixels > allowedChangedPixels { return false }
                }
            }
        }
        return true
    }

    /// 灰度缩略图的宽度上限。粗尺度（192）覆盖的位移范围大、速度快；
    /// 细尺度（480）量化误差小，用来在粗解附近做窄窗精修。
    private static let coarseGrayWidth = 192
    private static let fineGrayWidth = 480

    private static func grayscale(_ image: CGImage, width targetWidth: Int = 192) -> GrayImage? {
        let width = min(targetWidth, image.width)
        let height = max(16, Int(CGFloat(image.height) * CGFloat(width) / CGFloat(image.width)))
        var pixels = [UInt8](repeating: 0, count: width * height)
        let created = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let base = bytes.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return created ? GrayImage(width: width, height: height, pixels: pixels) : nil
    }

    private func renderSegments() -> CGImage? {
        let images = renderedSegments
        guard let first = images.first else { return nil }
        let totalHeight = images.reduce(0) { $0 + $1.height }
        guard let context = CGContext(
            data: nil,
            width: first.width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return nil }

        // 注意：不翻 CTM。实测裸 CGContext 里 draw(image) 本来就是正立的，
        // 先翻再画会把长图上下颠倒（与跨屏拼接器同款 bug）。
        // 顶部固定栏、内容段、底部固定栏依次排列，各栏只画一次。
        var yUp: CGFloat = CGFloat(totalHeight)
        for segment in images {
            let h = CGFloat(segment.height)
            yUp -= h
            context.draw(segment, in: CGRect(x: 0, y: yUp, width: CGFloat(first.width), height: h))
        }
        return context.makeImage()
    }

    #if DEBUG
    /// 验收模式：写完验收图后不退出，把结果条留在屏幕上供人工/自动化检查。
    static var keepsAuditResultBarOpen = false

    /// 将真实滚动截图验收产生的完整拼接结果写到临时目录，便于人工检查原图。
    func writeAuditImage(to url: URL) -> Bool {
        guard let image = renderSegments() else { return false }
        return writeAuditImage(image, to: url)
    }

    func configureAuditImageOutput(to url: URL?) {
        auditOutputURL = url
    }

    /// 无人值守实测专用：--audit-scroll-step= / --audit-scroll-sleep= 临时覆盖
    /// 步长和拍后等待。每个取值都要跑整页并与基准成品逐像素比对，一致才考虑
    /// 写回默认值；正式包没有这两个开关，行为只由常量决定。
    private func applyAuditOverrides() {
        let arguments = ProcessInfo.processInfo.arguments
        if let argument = arguments.first(where: { $0.hasPrefix("--audit-scroll-step=") }),
           let step = Int32(argument.dropFirst("--audit-scroll-step=".count)), step > 0 {
            automaticScrollStep = step
        }
        if let argument = arguments.first(where: { $0.hasPrefix("--audit-scroll-sleep=") }),
           let milliseconds = UInt64(argument.dropFirst("--audit-scroll-sleep=".count)) {
            automaticScrollSettleDelay = milliseconds > 0 ? .milliseconds(milliseconds) : .zero
        }
    }

    private func writeAuditImage(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "public.png" as CFString,
            1,
            nil
        ) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
    #endif

    /// 实时预览只合成低分辨率缩略图，避免每次追加都重建数万像素高的成片。
    private func updateLivePreview() {
        let images = renderedSegments
        guard let first = images.first else {
            livePreviewImage = nil
            return
        }
        let totalHeight = images.reduce(0) { $0 + $1.height }
        let maxWidth: CGFloat = 300
        let maxHeight: CGFloat = 860
        let scale = min(
            maxWidth / CGFloat(first.width),
            maxHeight / CGFloat(totalHeight),
            1
        )
        let width = max(1, Int((CGFloat(first.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(totalHeight) * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { return }

        context.interpolationQuality = .medium
        // 逐段按整数行边界绘制：小数 y/高度会让每段在非整数像素上抗锯齿，
        // 段间留下半像素缝隙——表现为预览里的横线（成品走全分辨率整数
        // 绘制没有这个问题，因此只有预览可见）。
        var cumulativeRows = 0
        var previousTopRow = 0
        var segmentRows: [(top: Int, bottom: Int)] = []
        segmentRows.reserveCapacity(images.count)
        for segment in images {
            cumulativeRows += segment.height
            let topRow = min(height, Int((CGFloat(cumulativeRows) * scale).rounded()))
            segmentRows.append((previousTopRow, topRow))
            previousTopRow = topRow
        }
        for (index, segment) in images.enumerated() {
            let rows = segmentRows[index]
            guard rows.bottom > rows.top else { continue }
            context.draw(
                segment,
                in: CGRect(
                    x: 0,
                    y: CGFloat(height - rows.bottom),
                    width: CGFloat(width),
                    height: CGFloat(rows.bottom - rows.top)
                )
            )
        }
        guard let image = context.makeImage() else { return }
        livePreviewImage = NSImage(
            cgImage: image,
            size: NSSize(width: CGFloat(width), height: CGFloat(height))
        )
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "滚动截图"
        alert.informativeText = message
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }

    private func reset(keepStatus: Bool = false) {
        targetRect = nil
        targetProcessID = nil
        previousImage = nil
        fixedBandsLocked = false
        fixedTopPx = 0
        fixedBottomPx = 0
        fixedHeaderImage = nil
        fixedFooterImage = nil
        segments.removeAll()
        tracker = nil
        lastScrollDirection = nil
        stitchHeadRows = []
        stitchTailRows = []
        scrollbarWidthPx = 0
        scrollbarDetected = false
        stickyHeaderPx = 0
        stickyHeaderDetectionDone = false
        stickyHeaderSamplesTaken = 0
        capturedFrameCount = 0
        stitchedHeight = 0
        unchangedRounds = 0
        mismatchRounds = 0
        endVerificationAttempted = false
        hasObservedGrowth = false
        lastCaptureFailureDescription = nil
        lastSampledScrollRows = nil
        automaticCommandedPointsSinceAnchor = 0
        lastUnchangedWasExact = false
        lastMismatchHadStationaryBody = false
        featureAnchor = nil
        pendingSmallStep = nil
        smallStepBlocked = false
        lastFeatureRows = nil
        #if DEBUG
        auditOutputURL = nil
        #endif
        removeScrollTakeoverMonitor()
        lastAutomaticScrollPostedAt = nil
        lastAutomaticScrollWheel1 = nil
        mode = .manual
        isPaused = false
        isFinishing = false
        isAwaitingStart = false
        livePreviewImage = nil
        if !keepStatus { statusMessage = "请选择要滚动的区域" }
    }

    #if DEBUG
    func prepareAuditState(image: NSImage?) {
        isActive = true
        isAwaitingStart = false
        isPaused = false
        isFinishing = false
        mode = .automatic
        capturedFrameCount = 9
        stitchedHeight = 6_480
        statusMessage = "自动向下滚动中；可随时暂停或完成"
        livePreviewImage = image
    }
    #endif
}

@MainActor
final class ScrollCaptureStatusBarController {
    static let shared = ScrollCaptureStatusBarController()
    private var panels: [NSPanel] = []
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?

    private init() {}

    func show(on screen: NSScreen? = nil, targetRect pointsRect: CGRect? = nil) {
        dismiss()
        guard let targetScreen = resolvedScreen(screen, pointsRect: pointsRect) else { return }
        let screenFrame = targetScreen.frame
        let fallback = CGRect(
            x: screenFrame.midX - min(screenFrame.width * 0.32, 520),
            y: screenFrame.midY - min(screenFrame.height * 0.32, 340),
            width: min(screenFrame.width * 0.64, 1_040),
            height: min(screenFrame.height * 0.64, 680)
        )
        let clippedTarget = pointsRect.map {
            Self.appKitRect(from: $0).intersection(screenFrame)
        }
        let targetRect: CGRect
        if let clippedTarget,
           !clippedTarget.isNull,
           clippedTarget.width > 1,
           clippedTarget.height > 1 {
            targetRect = clippedTarget
        } else {
            targetRect = fallback
        }

        showDimmingPanels(around: targetRect, in: screenFrame)
        showTargetOutline(targetRect)
        showLivePreview(anchoredTo: targetRect, in: screenFrame)
        showControls(anchoredTo: targetRect, in: screenFrame)
        installEscapeMonitors()
    }

    func dismiss() {
        removeEscapeMonitors()
        for panel in panels {
            panel.orderOut(nil)
        }
        panels.removeAll()
    }

    func bringToFront() {
        for panel in panels {
            panel.orderFrontRegardless()
        }
    }

    #if DEBUG
    /// 审计用：控制条面板设了 sharingType = .none（不让自己被截进长图），
    /// 屏幕截图拍不到它；这里把它直接画成 PNG，用来肉眼核对排版。
    func auditSnapshotControlBar(to path: String) {
        for panel in panels {
            guard let host = panel.contentView, host.frame.width >= 600 else { continue }
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { continue }
            try? FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true
            )
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
    #endif

    private func resolvedScreen(_ preferred: NSScreen?, pointsRect: CGRect?) -> NSScreen? {
        if let pointsRect {
            let rect = Self.appKitRect(from: pointsRect)
            if let matching = NSScreen.screens.first(where: { !$0.frame.intersection(rect).isNull }) {
                return matching
            }
        }
        return preferred ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// RegionSelection 使用主屏左上原点的 CG 坐标；悬浮窗使用 AppKit 左下原点。
    private static func appKitRect(from pointsRect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? pointsRect.maxY
        return CGRect(
            x: pointsRect.minX,
            y: primaryHeight - pointsRect.maxY,
            width: pointsRect.width,
            height: pointsRect.height
        )
    }

    private func showDimmingPanels(around target: CGRect, in screen: CGRect) {
        let rects = [
            CGRect(x: screen.minX, y: target.maxY, width: screen.width, height: screen.maxY - target.maxY),
            CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: target.minY - screen.minY),
            CGRect(x: screen.minX, y: target.minY, width: target.minX - screen.minX, height: target.height),
            CGRect(x: target.maxX, y: target.minY, width: screen.maxX - target.maxX, height: target.height),
        ]
        for rect in rects where rect.width > 0.5 && rect.height > 0.5 {
            let view = NSView(frame: CGRect(origin: .zero, size: rect.size))
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.46).cgColor
            _ = makePanel(frame: rect, contentView: view, ignoresMouseEvents: true)
        }
    }

    private func showTargetOutline(_ target: CGRect) {
        let root = ScrollCaptureTargetOutlineView(size: target.size).runeTypography()
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: target.size)
        _ = makePanel(frame: target, contentView: host, ignoresMouseEvents: true)
    }

    private func showLivePreview(anchoredTo target: CGRect, in screen: CGRect) {
        let width: CGFloat = min(300, max(220, screen.width * 0.18))
        let height: CGFloat = min(860, screen.height - 80)
        let gap: CGFloat = 14
        let x: CGFloat
        if target.minX - screen.minX >= width + gap {
            x = target.minX - width - gap
        } else if screen.maxX - target.maxX >= width + gap {
            x = target.maxX + gap
        } else {
            x = screen.minX + 16
        }
        let y = min(
            max(target.minY, screen.minY + 16),
            screen.maxY - height - 16
        )
        let frame = CGRect(x: x, y: y, width: width, height: height)
        let root = ScrollCaptureLivePreviewView(
            controller: .shared,
            maxSize: frame.size
        )
        .runeTypography()
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: frame.size)
        _ = makePanel(frame: frame, contentView: host, ignoresMouseEvents: true)
    }

    private func showControls(anchoredTo target: CGRect, in screen: CGRect) {
        let size = NSSize(width: 620, height: 60)
        let x = min(max(target.maxX - size.width, screen.minX + 12), screen.maxX - size.width - 12)
        let preferredY = target.minY - size.height - 12
        let y = preferredY >= screen.minY + 8 ? preferredY : target.minY + 12
        let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        let root = ScrollCaptureControlBarView(controller: .shared)
            .environment(\.colorScheme, .dark)
            .runeTypography()
        let host = NSHostingView(rootView: root)
        host.frame = CGRect(origin: .zero, size: size)
        _ = makePanel(frame: frame, contentView: host, ignoresMouseEvents: false, shadow: true)
    }

    @discardableResult
    private func makePanel(
        frame: CGRect,
        contentView: NSView,
        ignoresMouseEvents: Bool,
        shadow: Bool = false
    ) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = shadow
        panel.isReleasedWhenClosed = false
        // .screenSaver（层级 1000）高于普通应用窗口（0）：滚动截图全程目标应用
        // 在前台，这套浮层必须压在其上，用户才看得到"开始滚动"、实时预览，
        // 也点得到"完成"。别改成 maximumWindow——实测那样反而被选区浮层盖住。
        panel.level = .screenSaver
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.sharingType = .none
        panel.contentView = contentView
        panel.orderFrontRegardless()
        panels.append(panel)
        return panel
    }

    private func installEscapeMonitors() {
        removeEscapeMonitors()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            Task { @MainActor in
                await ScrollCaptureController.shared.handleEscape()
            }
            return nil
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in
                await ScrollCaptureController.shared.handleEscape()
            }
        }
    }

    private func removeEscapeMonitors() {
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
        localKeyMonitor = nil
        globalKeyMonitor = nil
    }
}

private struct ScrollCaptureTargetOutlineView: View {
    let size: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .strokeBorder(RuneTheme.cyan, lineWidth: 1.5)

            Text("\(Int(size.width)) × \(Int(size.height))")
                .font(RuneFont.mono(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.black.opacity(0.82))
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.94))
                )
                .padding(8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("滚动截图选区，宽 \(Int(size.width))，高 \(Int(size.height))")
    }
}

private struct ScrollCaptureLivePreviewView: View {
    @State var controller: ScrollCaptureController
    let maxSize: CGSize

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Spacer(minLength: 0)

            if let image = controller.livePreviewImage {
                let previewSize = fittedSize(for: image)
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: previewSize.width, height: previewSize.height)
                    .background(Color.white)
                    .overlay {
                        Rectangle()
                            .strokeBorder(Color.white.opacity(0.78), lineWidth: 1)
                    }
                    .shadow(color: Color.black.opacity(0.24), radius: 6, y: 3)
            } else {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在准备首帧")
                        .font(RuneFont.swiftUI(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 180, height: 100)
                .runeGlassSurface(cornerRadius: 12, elevation: .floating)
            }
        }
        .frame(width: maxSize.width, height: maxSize.height, alignment: .bottomTrailing)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("滚动截图实时预览，已拼接 \(controller.capturedFrameCount) 段，\(heightText)")
    }

    private var heightText: String {
        guard controller.stitchedHeight > 0 else { return "准备中" }
        if controller.stitchedHeight >= 10_000 {
            return String(format: "%.1f 万 px", Double(controller.stitchedHeight) / 10_000)
        }
        return "\(controller.stitchedHeight) px"
    }

    private func fittedSize(for image: NSImage) -> CGSize {
        let source = image.size
        guard source.width > 0, source.height > 0 else { return .zero }
        let availableHeight = max(maxSize.height - 34, 1)
        let scale = min(maxSize.width / source.width, availableHeight / source.height, 1)
        return CGSize(width: source.width * scale, height: source.height * scale)
    }
}

private struct ScrollCaptureControlBarView: View {
    @State var controller: ScrollCaptureController
    /// 「帮助」卡片：在同一块控制条里原地切换，不另开浮层——运行态浮层
    /// 数量保持和飞书一致（预览 + 控制条）。开始滚动后自动收起。
    @State private var showsHelp = false

    var body: some View {
        Group {
            if showsHelp, controller.isAwaitingStart {
                helpCard
            } else {
                controls
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 620, height: 58)
        .runeGlassSurface(cornerRadius: 12, elevation: .floating)
        .accessibilityElement(children: .contain)
    }

    private var controls: some View {
        HStack(spacing: 8) {
            // 状态文案并进控制条（飞书同款：运行态只有「预览 + 控制条」两块浮层，
            // 原来单独飘着的那条状态提示就是多余的一块）。最多两行：授权指引
            // 这类长句子一行放不下，截断了用户就不知道该去哪里开权限。
            Text(controller.statusMessage)
                .font(RuneFont.swiftUI(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.86))
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: 236, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(controller.statusMessage)

            // 飞书的「自动滚动 / 停止自动滚动」胶囊：文字写的是点下去会发生什么。
            Button {
                controller.toggleMode()
            } label: {
                Label(automaticScrollTitle, systemImage: ScrollCaptureMode.automatic.systemImage)
                    .font(RuneFont.swiftUI(size: 11, weight: .semibold))
                    .foregroundStyle(pillTint)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(
                        Capsule().fill(Color.white.opacity(0.07))
                    )
            }
            .buttonStyle(.plain)
            .help(automaticScrollHelp)
            .accessibilityLabel(automaticScrollHelp)

            Spacer(minLength: 6)

            // 段数与高度：原先挂在预览下面那个小胶囊，一并挪到控制条里
            Text(counterText)
                .font(RuneFont.mono(size: 9.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.78))
                .lineLimit(1)
                .accessibilityLabel(counterText)

            if controller.isAwaitingStart {
                // 飞书选区上「开始滚动截图」旁边就是「帮助」。只在开始前出现：
                // 开始后这个位置让给暂停键，控制条宽度不变。
                Button {
                    showsHelp = true
                } label: {
                    Image(systemName: "questionmark")
                        .font(RuneFont.swiftUI(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .help("滚动截图帮助")
                .accessibilityLabel("滚动截图帮助")
            } else {
                Button {
                    controller.togglePause()
                } label: {
                    Image(systemName: controller.isPaused ? "play.fill" : "pause.fill")
                        .font(RuneFont.swiftUI(size: 11, weight: .semibold))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .disabled(controller.capturedFrameCount == 0 || controller.isFinishing)
                .help(controller.isPaused ? "继续滚动截图" : "暂停滚动截图")
                .accessibilityLabel(controller.isPaused ? "继续滚动截图" : "暂停滚动截图")
            }

            Button {
                controller.cancel()
            } label: {
                Image(systemName: "xmark")
                    .font(RuneFont.swiftUI(size: 12, weight: .semibold))
                    .foregroundStyle(RuneTheme.signal)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .help("取消滚动截图")
            .accessibilityLabel("取消滚动截图")

            Button {
                if controller.isAwaitingStart {
                    Task { await controller.beginCapture() }
                } else {
                    Task { await controller.stop() }
                }
            } label: {
                if controller.isAwaitingStart {
                    RuneTheme.primaryButtonLabel("开始滚动")
                } else {
                    Image(systemName: "checkmark")
                        .font(RuneFont.swiftUI(size: 12, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.82))
                        .frame(width: 34, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(RuneTheme.cyan)
                        )
                }
            }
            .buttonStyle(RuneTheme.RunePressStyle())
            .disabled(controller.capturedFrameCount == 0 || controller.isFinishing)
            .help(controller.isAwaitingStart ? "开始捕获滚动内容" : "完成并生成长图")
            .accessibilityLabel(controller.isAwaitingStart ? "开始滚动截图" : "完成滚动截图")
        }
    }

    /// 「帮助」卡片（飞书同款入口；三条提示是 Rune 自己的文案，写的都是 Rune
    /// 的真实行为，说法参照飞书官方文档《录屏和滚动截图》对同一流程的描述：
    /// 自动向下滚动 / 可改为自己滚 / 随时停止）。
    private var helpCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(helpTips.enumerated()), id: \.offset) { index, tip in
                    Text("\(index + 1). \(tip)")
                        .font(RuneFont.swiftUI(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.86))
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Button {
                showsHelp = false
            } label: {
                RuneTheme.compactButtonLabel("知道了", emphasized: true)
            }
            .buttonStyle(RuneTheme.RunePressStyle())
            .help("收起帮助")
            .accessibilityLabel("收起滚动截图帮助")
        }
    }

    private var helpTips: [String] {
        var tips: [String] = []
        if controller.accessibilityTrusted {
            tips.append("点「开始滚动」后页面会自动向下滚，滚到底自动停下")
        } else {
            tips.append("自动滚动需要「辅助功能」权限，点「授权自动滚动」去开启")
        }
        tips.append("想自己控制：滚一下滚轮，或把鼠标移出选区，就改回手动滚动")
        tips.append("随时点右侧的完成按钮生成长图；点取消或按 Esc 退出")
        return tips
    }

    /// 胶囊上的字 = 点下去会发生什么（飞书同款）。
    private var automaticScrollTitle: String {
        if controller.mode == .automatic { return "停止自动滚动" }
        return controller.accessibilityTrusted ? "自动滚动" : "授权自动滚动"
    }

    private var automaticScrollHelp: String {
        if controller.mode == .automatic { return "停止自动滚动，改为自己滚动" }
        if controller.accessibilityTrusted { return "改为自动向下滚动页面" }
        return "自动滚动需要「辅助功能」权限，点击去授权"
    }

    private var pillTint: Color {
        controller.mode == .automatic ? RuneTheme.cyan : RuneTheme.textSecondary
    }

    /// 「N 段 · 高 XXX px」——预览里那块小胶囊的内容，挪到这里
    private var counterText: String {
        guard controller.stitchedHeight > 0 else { return "准备中" }
        let height: String
        if controller.stitchedHeight >= 10_000 {
            height = String(format: "%.1f万 px", Double(controller.stitchedHeight) / 10_000)
        } else {
            height = "\(controller.stitchedHeight) px"
        }
        return "\(controller.capturedFrameCount) 段 · \(height)"
    }
}
