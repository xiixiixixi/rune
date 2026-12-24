import AppKit
import CaptureKit
import CaptureKitSCK
import OSLog
import SwiftUI

/// Coordinates the full capture pipeline: hide window -> capture -> sound -> preview/editor.
@MainActor
@Observable
final class CaptureOrchestrator {
    static let shared = CaptureOrchestrator()
    private static let transitionLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.tc.rune",
        category: "ScrollCaptureTransition"
    )

    private(set) var lastCaptureURL: URL?
    private var captureInProgress = false
    private var captureScreen: NSScreen?

    /// 基于 ScreenCaptureKit 的单帧截图引擎，供全屏、区域、窗口和 OCR 使用。
    private let sckEngine = SCKStillCaptureBackend()

    private init() {}

    func performCapture(_ action: ShortcutService.Action, on screen: NSScreen? = nil) async {
        // 截图和权限引导都是交互流程；重复热键直接忽略，不能排队后连续弹窗。
        guard !captureInProgress else { return }
        captureInProgress = true
        captureScreen = screen
        defer {
            captureScreen = nil
            captureInProgress = false
        }
        await executeCapture(action)
    }

    private func executeCapture(_ action: ShortcutService.Action) async {
        switch action {
        case .region, .main:
            // 区域+窗口+全屏三合一交互；main=单一主入口 ⌘⇧A（功能截完再展示）
            await captureRegionViaSCK()
        case .fullscreen:
            // 区域+窗口+全屏合并：三种截图同一交互
            // （拖拽=区域 / 点窗口=整窗 / 点桌面空白=全屏）。
            // 旧 captureFullscreenViaSCK 保留但不再触发。
            await captureRegionViaSCK()
        case .window:
            // 区域+窗口合并：窗口截图并入区域交互（悬停识别窗口单击截取，
            // 拖拽=自定义区域）。旧 WindowPickerOverlay 保留但不再触发。
            await captureRegionViaSCK()
        case .ocr:
            await performOCR()
        case .colorPicker:
            await performColorPick()
        case .recording:
            break
        case .burst:
            // 连拍在 ShortcutService 热键回调里直接处理（开始/停止），不走 orchestrator。
            break
        case .pastePin:
            // 贴剪贴板同样在 ShortcutService 热键回调里直接处理。
            break
        }
    }

    // MARK: - Private

    /// M1 TCC 引导：截图前检查屏幕录制权限，未授权时弹引导框并打开系统设置。
    /// 返回 false 表示无权限（调用方应中止截图）。
    private func ensureScreenCapturePermission(
        for purpose: ScreenCapturePermissionPurpose
    ) async -> Bool {
        await ScreenCapturePermissionController.shared.ensurePermission(
            for: purpose,
            on: captureScreen
        )
    }

    /// M1 第⑤步：全屏截图经 ScreenCaptureKit 单帧引擎，直接拿到内存中的 CGImage，
    /// 省掉旧流程"写临时文件再读回"的重复 IO。后处理（美化/保存/预览）与旧流程一致。
    private func captureFullscreenViaSCK() async {
        guard await ensureScreenCapturePermission(for: .screenshot) else { return }
        let delay = AppPreferences.selfTimerDelay
        if delay != .off {
            await CountdownOverlay.shared.showCountdown(seconds: delay.rawValue)
        }

        let frame: CapturedFrame
        do {
            if let captureScreen, let displayID = Self.displayID(for: captureScreen) {
                frame = try await sckEngine.capture(.display(displayID))
            } else {
                frame = try await sckEngine.capture(.fullscreen)
            }
        } catch {
            print("全屏截图失败：\(error.localizedDescription)")
            showCaptureError("截图失败", detail: "没有抓到屏幕画面，请重试")
            return
        }

        ScreenCapture.shared.playShutterSound()
        await processCapturedFrame(frame)
    }

    /// M1 第⑤步（续）：区域截图经应用自己的 RegionSelectionOverlay 拿选区，
    /// 再走 SCK 引擎截取该区域。不再用 screencapture -s 系统命令。
    private func captureRegionViaSCK() async {
        guard await ensureScreenCapturePermission(for: .screenshot) else { return }
        let delay = AppPreferences.selfTimerDelay
        if delay != .off {
            await CountdownOverlay.shared.showCountdown(seconds: delay.rawValue)
        }

        // 拖框期间后台预热引擎（屏幕清单+采集管线），松手即拍
        prewarmEngineInBackground()

        // 1. 弹应用自己的选区 overlay，拿全局点坐标矩形
        let selection = await RegionSelectionOverlay().selectRegion()
        guard let selection else { return }  // 用户取消（Esc 等）

        // 1.5 模式条分流（飞书同款）：选区顶部那条模式条选的是哪一项，
        // 松手后就按哪条流程走。不用退出当前截图再按另一个热键重来一遍。
        await route(mode: selection.mode, selection: selection)
    }

    /// 模式条分流的唯一收口：从「滚动长图」「录屏」等别的入口进来时，
    /// 用户在模式条上改成了另一项，也从这条路走，行为保持一致。
    func route(mode: CaptureMode, selection: RegionSelection) async {
        switch mode {
        case .region:
            await processRegionSelection(selection)
        case .scroll:
            await ScrollCaptureController.shared.start(
                on: captureScreen,
                presetRegion: selection.pointsRect,
                source: selection.source
            )
        case .recording:
            // 飞书录屏面板同款：开录之前先把「要录什么」摆出来——
            // 输出格式、扬声器、麦克风、摄像头（画中画）、鼠标设置。
            // 用户选完再开录，而不是按下去就直接录、想要哪个设置再去偏好里翻。
            let chosen = await RecordingOptionsPanelController.shared.present(
                options: .fromPreferences(),
                on: captureScreen
            )
            guard let chosen else { return }
            chosen.saveToPreferences()
            do {
                let started = try await ScreenRecordingManager.shared.startAreaRecording(
                    selection: selection,
                    on: captureScreen,
                    options: chosen
                )
                if started {
                    RecordingStatusBarController.shared.show(on: captureScreen)
                }
            } catch {
                showCaptureError("录屏失败", detail: error.localizedDescription)
            }
        case .text:
            await performOCR(selection: selection)
        }
    }

    /// 已经选好区域时的普通截图流程（原 captureRegionViaSCK 的后半段）。
    private func processRegionSelection(_ selection: RegionSelection) async {

        // 2. 成片优先用选区阶段那张定格帧。
        //
        //    它才是用户看到并据以框选的那一帧：菜单栏下拉、右键菜单、tooltip
        //    这类"一离开就消失"的内容只有它还在。此前的做法是蒙层退出后重抓
        //    一张，结果用户框的是菜单，落盘的是菜单消失后的画面；确认台里也会
        //    出现"选区外还留着菜单、选区内已经没了"的割裂。
        //
        //    定格帧可信的前提是 excludingApplications 真的排除了 Rune 自己
        //    （见 frozenFramesExcludedSelf）。没排除成功时帧里会带我们那层
        //    30% 黑蒙版，那就宁可退回重抓——内容变了总好过把蒙版烤进成片。
        let cleanDisplayFrame: CapturedFrame
        if let frozen = selection.frozenFrame {
            cleanDisplayFrame = Self.displayFrame(from: frozen, displayID: selection.displayID)
        } else {
            do {
                cleanDisplayFrame = try await sckEngine.capture(.display(selection.displayID))
            } catch {
                print("区域截图失败：\(error.localizedDescription)")
                showCaptureError("截图失败", detail: "选区没有保存，请重新截一次")
                return
            }
        }

        guard let cleanRegionFrame = Self.cropDisplayFrame(
            cleanDisplayFrame,
            selection: selection
        ) else {
            showCaptureError("截图失败", detail: "选区范围无效，请重新截一次")
            return
        }

        // 点击窗口时优先使用独立窗口帧；若窗口在退场瞬间关闭，仍用刚抓到的
        // 干净整屏裁片兜底。普通拖框只使用同一张干净帧，背景和成片不会错帧。
        let frame: CapturedFrame
        if let windowID = selection.windowID,
           let windowFrame = try? await sckEngine.capture(.window(windowID)) {
            frame = windowFrame
        } else {
            frame = cleanRegionFrame
        }

        ScreenCapture.shared.playShutterSound()
        // 冻结屏+底部工具栏跟随实际框选所在屏（而非按热键时鼠标所在屏）
        await processCapturedFrame(
            frame,
            on: Self.screen(forDisplayID: selection.displayID),
            region: selection.pointsRect,
            backgroundImage: cleanDisplayFrame.image,
            source: selection.source,
            // 「框选后」偏好决定走向；框选时按着 ⌥ 就反转它。
            skipConfirm: Self.shouldSkipConfirm(togglesQuickCopy: selection.togglesQuickCopy)
        )
    }

    /// 快速模式判定：默认跟随「框选后」偏好，框选时按着 ⌥ 则取反。
    private static func shouldSkipConfirm(togglesQuickCopy: Bool) -> Bool {
        let quickByDefault = AppPreferences.captureFlow == .quickCopy
        return togglesQuickCopy ? !quickByDefault : quickByDefault
    }

    /// M1 第⑤步（续）：窗口截图经应用自己的 WindowPickerOverlay 拿窗口 ID，
    /// 再走 SCK 引擎截取该窗口。不再用 screencapture -w 系统命令。
    /// 从蒙层退出后的干净整屏帧按选区裁剪成图。pointsRect 是 CG 全局点坐标
    /// （主屏左上原点），整屏帧只覆盖 selection.displayID，先换算到屏内局部点、再乘
    /// 图像实际像素比（图像宽 ÷ 显示器点宽，Retina 下为 2）。
    /// 单击选窗口时 pointsRect 即该窗口全局矩形，同一条路径直接可用。
    /// 把选区阶段的定格帧包成 CapturedFrame：像素尺寸推到点坐标的比例，
    /// 与 SCK 实拍帧同构，后续 cropDisplayFrame 走完全相同的路径。
    private static func displayFrame(
        from image: CGImage,
        displayID: CGDirectDisplayID
    ) -> CapturedFrame {
        let displayBounds = CGDisplayBounds(displayID)
        return CapturedFrame(
            image: image,
            scaleFactor: CGFloat(image.width) / max(displayBounds.width, 1),
            displayID: displayID
        )
    }

    /// 像素换算与钳制见 SelectionGeometry.visiblePixelRect（纯函数，有单测）：
    /// 越界选区裁到图像内而非判死，只有完全不相交才返回 nil。
    private static func cropDisplayFrame(
        _ displayFrame: CapturedFrame,
        selection: RegionSelection
    ) -> CapturedFrame? {
        let image = displayFrame.image
        let displayBounds = CGDisplayBounds(selection.displayID)
        guard let pixelRect = SelectionGeometry.visiblePixelRect(
            pointsRect: selection.pointsRect,
            displayBounds: displayBounds,
            imageSize: CGSize(width: image.width, height: image.height)
        ), let cropped = image.cropping(to: pixelRect) else { return nil }
        return CapturedFrame(
            image: cropped,
            scaleFactor: CGFloat(image.width) / max(displayBounds.width, 1),
            displayID: selection.displayID
        )
    }

    /// 后台预热截图引擎（不阻塞当前流程）。
    /// 屏幕清单查询 0.5–1.5s 是截图卡顿的元凶；在 overlay 交互期间提前做完。
    private func prewarmEngineInBackground() {
        // 未授权时查询 SCShareableContent 会触发 macOS 原生录屏授权框。预热只能
        // 发生在已经授权之后，绝不能因为启动 Rune 或 25 秒保温轮询打扰用户。
        guard CGPreflightScreenCaptureAccess() else { return }
        Task.detached(priority: .userInitiated) { [sckEngine] in
            try? await sckEngine.prewarm()
        }
    }

    #if DEBUG
    /// 审计用：同步等屏幕清单和采集管线焐热（模拟"应用常驻后台"再唤起截图）。
    func warmEngineForAudit() async {
        guard CGPreflightScreenCaptureAccess() else { return }
        try? await sckEngine.prewarm()
    }
    #endif

    /// 供启动时调用：把引擎焐热，首次截图也快。
    /// 并启动常驻保温：每 25 秒后台续一次热（缓存 TTL 30s），
    /// 消灭"启动 30 秒后第一次截图回到冷启动慢 1-2.5s"的问题。
    private var keepAliveTask: Task<Void, Never>?

    func prewarm() {
        guard CGPreflightScreenCaptureAccess() else { return }
        prewarmEngineInBackground()
        guard keepAliveTask == nil else { return }
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled else { break }
                guard CGPreflightScreenCaptureAccess() else { continue }
                self?.prewarmEngineInBackground()
            }
        }
    }

    private func captureWindowViaSCK() async {
        guard await ensureScreenCapturePermission(for: .screenshot) else { return }
        // 挑窗口期间后台预热引擎
        prewarmEngineInBackground()
        // 1. 弹窗口选择器，拿 CGWindowID
        let selection = await WindowPickerOverlay().pickWindow()
        guard let selection else { return }  // 用户取消

        // 2. 走 SCK 引擎截取该窗口
        let frame: CapturedFrame
        do {
            frame = try await sckEngine.capture(.window(selection.windowID))
        } catch {
            print("窗口截图失败：\(error.localizedDescription)")
            showCaptureError("窗口截图失败", detail: "这个窗口暂时无法捕获，请重试")
            return
        }

        ScreenCapture.shared.playShutterSound()
        await processCapturedFrame(frame)
    }
    /// 处理一张截图（全屏/区域/窗口通用）：**先确认后保存**（docs/交互设计.md 确认模式）。
    ///
    /// 流程：截图 → 确认模式（冻结屏+底部工具栏，可就地标注）→
    /// - 取消/Esc：直接 return，零残留（不写文件、不建历史）
    /// - 保存/Enter：带着标注走落盘链（临时文件→HistoryStore→美化烘焙标注→预览）
    private func processCapturedFrame(
        _ frame: CapturedFrame,
        on screen: NSScreen? = nil,
        region: CGRect? = nil,
        backgroundImage: CGImage? = nil,
        source: CaptureSource? = nil,
        skipConfirm: Bool = false
    ) async {
        let annotations: [AnnotationItem]?
        let disposition: ConfirmDisposition

        if skipConfirm {
            // 快速模式：不弹确认台，等同在确认台上点「复制」——
            // 进剪贴板 + 素材库，用户文件夹零写入。
            annotations = []
            disposition = .copyOnly
        } else {
            // 确认模式：用户在冻结屏上标注，点保存才继续。
            // 「滚动长图」会以 nil 结束确认并留下 pendingScrollRegion → 转滚动截图。
            annotations = await CaptureConfirmController.shared.present(
                image: frame.image,
                on: screen ?? captureScreen,
                region: region,
                backgroundImage: backgroundImage,
                source: source
            )
            if CaptureConfirmController.shared.pendingScrollRequested {
                let scrollRegion = CaptureConfirmController.shared.pendingScrollRegion
                let scrollSource = CaptureConfirmController.shared.pendingScrollSource
                CaptureConfirmController.shared.clearPendingScroll()
                Self.transitionLogger.notice(
                    "Consuming long-image transition regionPresent=\(scrollRegion != nil, privacy: .public) targetPID=\(scrollSource?.processID ?? -1, privacy: .public)"
                )
                await ScrollCaptureController.shared.start(
                    on: screen,
                    presetRegion: scrollRegion,
                    source: scrollSource
                )
                Self.transitionLogger.notice("Long-image controller start returned")
                return
            }
            if CaptureConfirmController.shared.pendingBurstRequested {
                let burstRegion = CaptureConfirmController.shared.pendingBurstRegion
                CaptureConfirmController.shared.clearPendingBurst()
                if let burstRegion {
                    BurstCaptureController.shared.configureAndBegin(
                        presetMode: .burst,
                        on: screen,
                        region: burstRegion
                    )
                } else {
                    await BurstCaptureController.shared.prepareAndBegin(
                        presetMode: .burst,
                        on: screen
                    )
                }
                return
            }
            disposition = CaptureConfirmController.shared.disposition
        }

        guard let annotations else { return }   // 取消：零残留

        // 确认画布选区调整（拖角/边）后的成图；未调整时为原图。
        // 快速模式没有确认台，绝不能读 confirmedImage——它只在 present() 里重置，
        // 否则会拿到上一张截图调整后的裁剪图。
        let finalImage = skipConfirm
            ? frame.image
            : (CaptureConfirmController.shared.confirmedImage ?? frame.image)
        guard let tempURL = writeCGImageToTemp(finalImage) else { return }

        guard let record = await HistoryStore.shared.importCapture(
            from: tempURL,
            source: source
        ) else {
            try? FileManager.default.removeItem(at: tempURL)
            showCaptureError("截图没有保存", detail: "请检查磁盘空间后重试")
            return
        }
        let capturedURL = HistoryStore.shared.urlForRecord(record)
        lastCaptureURL = capturedURL

        // 清理临时文件（importCapture 已复制到保存目录）
        try? FileManager.default.removeItem(at: tempURL)

        await galleryApplyAndSave(
            capturedURL,
            recordID: record.id,
            annotations: annotations,
            disposition: disposition
        )
    }

    /// 供滚动截图等扩展功能复用统一的保存、美化、历史与预览流程。
    func processExternalFrame(_ frame: CapturedFrame) async {
        await processCapturedFrame(frame)
    }

    /// 滚动长图跑完后的"结果直出"（飞书同款）。
    ///
    /// 飞书在长图结束画面上直接给四个动作——编辑 / 下载 / 取消 / 保存到剪贴板，
    /// 长图预览就贴在旁边。Rune 之前一律把人丢回确认台：多一步不说，几千像素
    /// 高的长图在确认台里几乎没法标注操作。
    func presentScrollCaptureResult(_ frame: CapturedFrame, on screen: NSScreen?) {
        ScrollCaptureResultBarController.shared.show(
            image: frame.image,
            on: screen,
            actions: ScrollCaptureResultBarController.Actions(
                edit: { [weak self] in
                    ScrollCaptureResultBarController.shared.dismiss()
                    Task { @MainActor in
                        await self?.processCapturedFrame(frame)
                    }
                },
                download: { [weak self] in
                    ScrollCaptureResultBarController.shared.dismiss()
                    Task { @MainActor in
                        self?.downloadScrollCapture(frame)
                    }
                },
                cancel: {
                    ScrollCaptureResultBarController.shared.dismiss()
                },
                copyToClipboard: { [weak self] in
                    ScrollCaptureResultBarController.shared.dismiss()
                    Task { @MainActor in
                        // 走"快速模式"同一条路：进剪贴板 + 素材库，文件夹零写入。
                        await self?.processCapturedFrame(frame, skipConfirm: true)
                    }
                }
            )
        )
    }

    /// 「下载」：按 Rune 的保存位置与导出格式落盘，并告诉用户落在哪。
    private func downloadScrollCapture(_ frame: CapturedFrame) {
        guard let url = saveImage(frame.image) else {
            showCaptureError("保存失败", detail: "请检查保存目录权限后重试")
            return
        }
        ToastWindow.shared.show(
            title: "长图已保存",
            message: url.lastPathComponent,
            systemIcon: "arrow.down.to.line",
            on: captureScreen
        )
    }

    #if DEBUG
    /// 用内存测试帧驱动真正的“截图确认 → 长图”生产链路。这个入口不复制
    /// 转场逻辑，UI 自动化点击“长图”后仍由上面的 processCapturedFrame 消费。
    func processScrollTransitionAuditFrame(
        image: CGImage,
        on screen: NSScreen,
        region: CGRect,
        backgroundImage: CGImage?,
        source: CaptureSource?
    ) async {
        let frame = CapturedFrame(
            image: image,
            scaleFactor: screen.backingScaleFactor,
            displayID: Self.displayID(for: screen)
        )
        await processCapturedFrame(
            frame,
            on: screen,
            region: region,
            backgroundImage: backgroundImage,
            source: source
        )
    }

    /// 用内存测试帧驱动真正的「快速模式」生产链路（跳过确认台）。
    /// 和上面的长图入口一样，只是给 processCapturedFrame 传 skipConfirm，
    /// 不复制任何保存/历史/剪贴板逻辑，验收的就是线上那条路径。
    func processQuickCopyAuditFrame(image: CGImage, on screen: NSScreen) async {
        let frame = CapturedFrame(
            image: image,
            scaleFactor: screen.backingScaleFactor,
            displayID: Self.displayID(for: screen)
        )
        await processCapturedFrame(frame, on: screen, skipConfirm: true)
    }
    #endif

    /// 把 CGImage 写到临时目录，返回 URL。供 processFullscreenFrame 喂给 HistoryStore。
    private func writeCGImageToTemp(_ cgImage: CGImage) -> URL? {
        let dir = NSTemporaryDirectory()
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let url = URL(fileURLWithPath: "\(dir)Rune_临时_\(stamp).png")
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "public.png" as CFString,
            1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return url
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber).map {
            CGDirectDisplayID($0.uint32Value)
        }
    }

    /// 显示器编号 → NSScreen（RegionSelection 只传编号，这里换回屏幕对象）。
    private static func screen(forDisplayID id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { displayID(for: $0) == id }
    }

    private func performColorPick() async {
        let overlay = ColorPickerOverlay()
        guard let hex = await overlay.pickColor() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(hex, forType: .string)
        ScreenCapture.shared.playShutterSound()
        ToastWindow.shared.show(
            title: "已复制",
            message: "颜色值 \(hex) 已复制到剪贴板",
            systemIcon: "eyedropper",
            on: captureScreen
        )
    }

    /// M3：OCR 取词。走应用自己的 RegionSelectionOverlay 选区 → SCK 截图 → OCRService 识别。
    /// 不再用老的 screencapture 命令 + ScreenCapture.captureAndOCR。
    private func performOCR(selection existingSelection: RegionSelection? = nil) async {
        guard await ensureScreenCapturePermission(for: .ocr) else { return }
        // 1. 选区（复用区域截图的选区 overlay）。
        //    主入口的模式条已经选好区域时直接拿来用，不再弹第二次。
        let selection: RegionSelection
        if let existingSelection {
            selection = existingSelection
        } else {
            guard let picked = await RegionSelectionOverlay().selectRegion(initialMode: .text) else { return }
            selection = picked
        }

        // 2. 取该区域的画面：优先用选区阶段那张定格帧（用户框的就是它，
        //    开着的菜单、悬停浮窗只有它还在），没有可信定格帧才现抓。
        let frame: CapturedFrame
        do {
            if let frozen = selection.frozenFrame,
               let cropped = Self.cropDisplayFrame(
                Self.displayFrame(from: frozen, displayID: selection.displayID),
                selection: selection
               ) {
                frame = cropped
            } else {
                frame = try await sckEngine.capture(.region(selection.pointsRect))
            }
        } catch {
            print("OCR 截图失败: \(error.localizedDescription)")
            showCaptureError("文字识别失败", detail: "选区没有捕获成功，请重试")
            return
        }

        // 3. OCR 识别（中英文 + 条码）
        do {
            let result = try await OCRService.shared.recognize(in: frame.image)
            guard !result.isEmpty else {
                ScreenCapture.shared.playShutterSound()
                ToastWindow.shared.show(
                    title: "文字识别",
                    message: "未识别到文字",
                    systemIcon: "doc.text.viewfinder",
                    on: captureScreen
                )
                return
            }
            ScreenCapture.shared.playShutterSound()
            OCRResultPanelController.shared.show(
                result: result,
                near: selection.pointsRect,
                on: captureScreen
            )
        } catch {
            print("OCR 识别失败: \(error.localizedDescription)")
            ToastWindow.shared.show(
                title: "文字识别失败",
                message: error.localizedDescription,
                systemIcon: "exclamationmark.triangle",
                on: captureScreen
            )
        }
    }

    private func galleryApplyAndSave(
        _ url: URL,
        recordID: UUID? = nil,
        annotations: [AnnotationItem] = [],
        disposition: ConfirmDisposition = .save
    ) async {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            showCaptureError("无法读取截图", detail: "原图仍保留在 Rune 历史中")
            return
        }

        let config = AppPreferences.defaultBeautifierConfig
        // 确认模式：标注随成品一起烘焙（底图 base 仍存无标注原图，编辑器可重编）
        let rendered = BeautifierRenderer.render(image: cgImage, config: config, annotations: annotations)

        guard let rendered else {
            showCaptureError("无法生成截图", detail: "原图仍保留在 Rune 历史中")
            return
        }

        // 仅复制：成品只留 Rune 库内一份，用户文件夹零写入。
        // 顺带把这条记录标成"仅复制"，素材库据此显示角标并提供补保存。
        if disposition == .copyOnly {
            guard let recordID else { return }
            guard let renderedURL = HistoryStore.shared.writeRendered(rendered, for: recordID) else {
                showCaptureError("截图没有保存", detail: "请检查磁盘空间后重试")
                return
            }
            HistoryStore.shared.markClipboardOnly(recordID)
            copyToClipboard(renderedURL)
            ToastWindow.shared.show(
                title: "已复制到剪贴板",
                message: "未保存到文件夹，可在素材库补存",
                systemIcon: "doc.on.doc",
                on: captureScreen
            )
            PreviewOverlay.shared.show(url: renderedURL, on: captureScreen, isClipboardOnly: true)
            return
        }

        let savedURL = saveImage(rendered)

        if let savedURL {
            if let recordID {
                HistoryStore.shared.setBeautifiedPath(savedURL.path, for: recordID)
            }
        }

        if AppPreferences.copyAfterSave, let savedURL {
            copyToClipboard(savedURL)
        }

        let displayURL = savedURL ?? url

        // 回车默认动作（复制+保存）优先提示剪贴板；「保存后复制」偏好次之
        if savedURL != nil, disposition == .copyAndSave {
            let appIcon = NSImage(named: "AppIcon") ?? NSApp.applicationIconImage
            ToastWindow.shared.show(
                title: "已复制到剪贴板",
                message: "截图已同时保存",
                icon: appIcon,
                on: captureScreen
            )
        } else if savedURL != nil {
            let appIcon = NSImage(named: "AppIcon") ?? NSApp.applicationIconImage
            ToastWindow.shared.show(
                message: AppPreferences.copyAfterSave ? "截图已保存并复制！" : "截图已保存！",
                icon: appIcon,
                on: captureScreen
            )
        } else {
            ToastWindow.shared.show(
                title: "无法写入所选文件夹",
                message: "原图已保存在 Rune 历史中，请检查保存位置",
                systemIcon: "exclamationmark.triangle",
                on: captureScreen
            )
        }

        PreviewOverlay.shared.show(url: displayURL, on: captureScreen)
    }

    private func saveImage(_ cgImage: CGImage) -> URL? {
        let dir = AppPreferences.saveDirectory
        let ext = AppPreferences.exportFormat.fileExtension
        // M2 自动命名保存：用 AppPreferences 生成器（系统截图风格），冲突加 _2/_3 后缀。
        let baseName = AppPreferences.generateFileName(ext: ext)
        let dirURL = URL(fileURLWithPath: dir)
        let stem = (baseName as NSString).deletingPathExtension
        var filename = baseName
        var url = dirURL.appendingPathComponent(filename)
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            filename = "\(stem)_\(suffix).\(ext)"
            url = dirURL.appendingPathComponent(filename)
            suffix += 1
        }

        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            AppPreferences.exportFormat.utType as CFString,
            1, nil
        ) else { return nil }

        var options: [CFString: Any] = [:]
        if AppPreferences.exportFormat == .jpeg {
            options[kCGImageDestinationLossyCompressionQuality] = AppPreferences.exportQuality
        }

        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)

        guard CGImageDestinationFinalize(destination) else { return nil }
        return url
    }

    private static var baseStorageDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("Rune/bases", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func baseImageURL(for url: URL) -> URL {
        let name = url.deletingPathExtension().lastPathComponent
        return baseStorageDir.appendingPathComponent("\(name).base.png")
    }

    /// 找出这个 URL 对应的底片（无标注原图）。
    /// 首选按记录精确解析：成品可能在用户文件夹（导出）或 Rune 库内（仅复制），
    /// 只有记录知道它的底片是谁。旧版本靠文件名猜 bases/，而底片和成品是两次
    /// generateFileName 生成的，跨过 1 秒边界名字就对不上——会把成品当底片二次烘焙。
    static func resolveRawSource(for url: URL) -> URL {
        if let record = HistoryStore.shared.record(matchingDisplayURL: url) {
            let rawURL = HistoryStore.shared.urlForRecord(record)
            if FileManager.default.fileExists(atPath: rawURL.path) {
                return rawURL
            }
        }

        // 旧记录兜底：bases/ 与改名前 BetterShot 目录。
        let baseURL = baseImageURL(for: url)
        if FileManager.default.fileExists(atPath: baseURL.path) {
            return baseURL
        }
        // 兼容改名前 BetterShot 目录中的原图。
        let oldSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("BetterShot/bases", isDirectory: true)
            .appendingPathComponent(baseURL.lastPathComponent)
        if FileManager.default.fileExists(atPath: oldSupport.path) {
            return oldSupport
        }
        // Legacy: check alongside the file for old .base.png files
        let legacyDir = url.deletingLastPathComponent()
        let legacyName = url.deletingPathExtension().lastPathComponent
        let legacyURL = legacyDir.appendingPathComponent("\(legacyName).base.png")
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            return legacyURL
        }
        return url
    }

    private func copyToClipboard(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([nsImage])
    }

    private func showCaptureError(_ title: String, detail: String) {
        ToastWindow.shared.show(
            title: title,
            message: detail,
            systemIcon: "exclamationmark.triangle",
            on: captureScreen
        )
    }
}
