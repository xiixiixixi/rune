import AppKit
import CaptureKit
import CaptureKitSCK
import OSLog
@preconcurrency import ScreenCaptureKit

struct RegionSelection {
    let pointsRect: CGRect  // In global display points (top-left origin, matching SCK coordinates)
    let scaleFactor: CGFloat
    /// 实际框选所在显示器的编号（NSScreen 非 Sendable 不能直接传出；
    /// 消费方用编号换回屏幕，冻结屏+工具栏跟随框选所在屏）
    let displayID: CGDirectDisplayID
    /// 区域+窗口合并模式：单击命中窗口时为该窗口 ID（nil = 普通拖拽选区）
    let windowID: CGWindowID?
    /// 截图来源应用。窗口点击为精确来源；区域框选取中心点最上层窗口。
    let source: CaptureSource?
    /// 松手时是否按着 ⌥：反转「框选后」偏好——平时走确认台的人不用改设置
    /// 就能快速复制一次，反之亦然。
    var togglesQuickCopy: Bool = false
    /// 选区阶段的那张定格帧（已排除 Rune 自身窗口）。
    /// 它就是用户框选时看到的那一帧，菜单栏下拉、右键菜单、tooltip 这类
    /// "一离开就消失"的内容只有它还在。nil = 这张帧不可信（共享清单里没找到
    /// Rune，excludingApplications 可能没生效），调用方必须重新抓。
    var frozenFrame: CGImage?
    /// 选区阶段模式条上选中的模式（飞书同款：截图 / 滚动截图 / 录屏 / 提取文字）。
    /// 选完区就按它决定后续走哪条流程，不用退出再按另一个热键。
    let mode: CaptureMode
}

/// 区域+窗口合并模式的候选窗口（Sendable：SCWindow 不能直接传出）。
struct WindowCandidate: Sendable {
    let id: CGWindowID
    let source: CaptureSource?
    /// SCWindow.frame 的原始值——**CG 坐标系：主屏左上为原点、y 向下**
    /// （探针实测：探针窗 AppKit y=500 → SCK 报 608 = 1440-500-332）。
    /// 尺寸=窗口实际 frame 不含阴影；SCShareableContent 顺序=前到后。
    let cgFrame: CGRect
    /// 所在屏的局部坐标（AppKit 左下原点；由 overlay 按屏换算填充）
    var localRect: CGRect = .zero
    /// 是不是"弹出层"窗口（下拉菜单、右键菜单、菜单栏菜单：系统给的层级是 101/102）。
    /// 这类窗口一有别的应用抢前台就被系统收掉，成片一律取选区时的定格帧，不现抓。
    var isPopup = false
}

@MainActor
final class RegionSelectionOverlay {

    private var overlayWindows: [NSWindow] = []
    private var continuation: CheckedContinuation<RegionSelection?, Never>?
    private var frozenFramesByDisplay: [CGDirectDisplayID: CGImage] = [:]
    /// 定格帧是否可信：只有确认 excludingApplications 生效了，帧里才没有我们的蒙层。
    private var frozenFramesExcludedSelf = false
    private var frontmostSource: CaptureSource?
    /// 模式条当前选中的模式。选区途中可改，松手时生效。
    private var selectedMode: CaptureMode = .region
    /// 窗口身份表（窗口 ID → 属于哪个 App）。由 ScreenCaptureKit 清单解析。
    private var windowIdentities: [CGWindowID: WindowIdentity] = [:]
    /// 定格那一刻开着的弹出层（下拉菜单、右键菜单）。系统原生菜单在浮层拿到
    /// 键盘焦点后就被收掉，窗口清单里再查不到它——可浮层上显示的定格帧里它
    /// 还在，用户点它就该截到它。所以把它们按定格时的位置一直留在候选里。
    private var frozenPopups: [WindowCandidate] = []
    /// 窗口清单周期刷新用的定时器。
    private var windowRefreshTimer: Timer?
    /// 各屏选区视图（刷新时回填窗口清单）。
    private var selectionViews: [(screen: NSScreen, view: SelectionView)] = []

    /// 系统层浮层不算候选窗口：控制中心、Dock、通知中心会在唤醒截图时
    /// 盖在最上面，认成它们等于没认窗口。
    static let ignoredSystemBundleIDs: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.dock",
        "com.apple.loginwindow",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.WindowManager",
    ]

    /// M1 §3.3：选区前先抓冻结帧。冻结帧作为 overlay 背景，使选区时屏幕内容不变化。
    private let freezeEngine = SCKStillCaptureBackend()

    /// - Parameter initialMode: 模式条的初始选中项。
    ///   从「滚动长图」入口进来时默认高亮滚动截图，从主入口进来默认截图。
    func selectRegion(initialMode: CaptureMode = .region) async -> RegionSelection? {
        await withCheckedContinuation { cont in
            self.continuation = cont
            self.selectedMode = initialMode
            Task { await self.showOverlays() }
        }
    }

    /// 定格结果：每屏一张定格帧 + 窗口身份表。
    private struct FrozenScreen {
        var frames: [CGDirectDisplayID: CGImage] = [:]
        var identities: [CGWindowID: WindowIdentity] = [:]
        /// 定格帧里确实没有 Rune 自己的窗口（排除生效，或本来就没有）。
        var excludesSelf = false
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.tc.rune",
        category: "RegionSelection"
    )

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    private func showOverlays() async {
        let crosshair = CrosshairCursor.shared.makeCursor()
        if let app = NSWorkspace.shared.frontmostApplication,
           app.bundleIdentifier != Bundle.main.bundleIdentifier,
           let name = app.localizedName {
            frontmostSource = CaptureSource(
                bundleIdentifier: app.bundleIdentifier,
                applicationName: name,
                windowTitle: nil,
                processID: app.processIdentifier
            )
        }

        // ① 先定格、后露面——只要屏幕清单是热的（常驻保温，通常都是）。
        //    定格时 Rune 的浮层还没建，屏幕原样：悬停才出现的 tooltip、点开的
        //    下拉都在定格帧里，这一帧里也绝不可能带着我们自己的蒙层。
        //    以前是浮层先盖上去、再抓定格：鼠标底下换了窗口，悬停类弹窗在
        //    这半秒到一秒里先没了，抓到的定格帧里已经没有它。
        //    清单是冷的（刚启动、刚睡醒，现查要半秒以上）就反过来：浮层先出场
        //    别让界面干等（"第一次拖拽没反应"就是界面出晚了），定格帧随后补上。
        let started = ContinuousClock.now
        let freezesFirst = (try? await freezeEngine.hasWarmShareableContent()) ?? false
        var frozen = freezesFirst ? await freezeScreenRememberingPopups() : FrozenScreen()
        if freezesFirst {
            Self.logger.notice(
                "Selection froze before showing frames=\(frozen.frames.count, privacy: .public) ms=\(Self.milliseconds(started.duration(to: .now)), privacy: .public)"
            )
        }
        let candidates = currentWindowCandidates()

        // ② 带着定格画面建浮层。面板不激活 Rune（见 OverlayPanel）：它只拿键盘
        //    焦点，用户开着的菜单、浮窗不会被系统收掉，长图也才有活的窗口可滚。
        var views: [(screen: NSScreen, view: SelectionView)] = []
        let screenNumberKey = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        for screen in NSScreen.screens {
            let window = OverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
            window.hasShadow = false
            window.ignoresMouseEvents = false
            window.acceptsMouseMovedEvents = true
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.becomesKeyOnlyIfNeeded = false
            window.animationBehavior = .none
            window.isMovable = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenPrimary]

            let displayID = (screen.deviceDescription[screenNumberKey] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) } ?? 0
            let overlayView = SelectionView(
                screen: screen,
                frozenFrame: frozen.frames[displayID],
                windows: [],
                fallbackSource: frontmostSource,
                cursor: crosshair
            ) { [weak self] rect, source, optionHeld in
                self?.finishSelection(
                    rect: rect,
                    screen: screen,
                    source: source,
                    optionHeld: optionHeld
                )
            } onSelectWindow: { [weak self] candidate, optionHeld in
                self?.finishWindowSelection(
                    candidate: candidate,
                    screen: screen,
                    optionHeld: optionHeld
                )
            } onCancel: { [weak self] in
                self?.cancelSelection()
            }

            window.contentView = overlayView
            window.orderFrontRegardless()
            overlayWindows.append(window)
            views.append((screen, overlayView))
        }
        applyWindowCandidates(candidates, to: views)
        selectionViews = views

        crosshair.push()
        crosshair.set()

        // ②' 冷清单：浮层已经出场，这里才抓定格并回填（界面从"实况"换成"定格"）。
        if !freezesFirst {
            frozen = await freezeScreenRememberingPopups()
            applyWindowCandidates(currentWindowCandidates(), to: views)
            Self.logger.notice(
                "Selection showed live first frames=\(frozen.frames.count, privacy: .public) ms=\(Self.milliseconds(started.duration(to: .now)), privacy: .public)"
            )
        }

        // ②'' 之后开着窗口清单刷新：唤醒之后新开的窗口/弹出的菜单也要能认。
        startWindowRefresh()

        // ③ 键盘焦点给主屏那块浮层：Esc 取消、方向键微调、回车确认都靠它。
        //    面板是不激活应用的那种，拿焦点不等于抢前台（飞书是抢前台）。
        //    代价：系统原生菜单（下拉、右键菜单）一有别的窗口拿走键盘焦点就会被
        //    系统收起，这一点绕不过来。所以成片取的是①那一步抓好的定格帧
        //    （清单冷时是②'补抓的那一帧），菜单在定格帧里，见
        //    CaptureOrchestrator.processRegionSelection。
        //    浮窗（popover）、面板这类不靠键盘跟踪的弹层不受影响，长图也才有
        //    活着的窗口可滚。
        overlayWindows.first?.makeKeyAndOrderFront(nil)
        Self.logger.notice(
            "Selection overlay shown freezesFirst=\(freezesFirst, privacy: .public) frames=\(frozen.frames.count, privacy: .public) ms=\(Self.milliseconds(started.duration(to: .now)), privacy: .public) key=\(self.overlayWindows.first?.isKeyWindow == true, privacy: .public)"
        )

        // ④ 模式条：飞书同款，顶部居中一条，框选途中可随时改模式。
        //    画在主屏那一块浮层视图上，拖框起点落在条上也不会吃掉拖拽。
        if let host = views.first {
            let barRect = CaptureModeBar.rect(on: host.screen)
            host.view.modeBarRect = barRect
            host.view.selectedMode = selectedMode
            host.view.onModePick = { [weak self] mode in
                self?.selectedMode = mode
            }
            host.view.needsDisplay = true
        }
    }

    /// 窗口身份（这个窗口属于哪个 App）。
    ///
    /// CGWindowList 只给进程号，自己用 NSRunningApplication 反查会把
    /// 辅助进程（com.google.Chrome.helper 之类）当成独立 App，
    /// 标签就写成 "Google Chrome Helper"。ScreenCaptureKit 的清单会
    /// 把辅助进程归到主应用，所以身份一律由它解析。
    struct WindowIdentity: Sendable {
        let bundleID: String
        let applicationName: String
        let title: String?
        let processID: pid_t
    }

    /// 现查的窗口清单：几何 + 前后顺序 + 是否还活着。
    ///
    /// 不用 ScreenCaptureContent 那份保温缓存（最长 30 秒）：用户**刚打开**
    /// 的窗口、刚弹出的菜单根本不在里面——唤醒截图时高亮会认成后面那层
    /// 的旧窗口，就是这个原因。
    ///
    /// CGWindowList 的返回顺序就是屏幕上从前往后 → 命中时取第一个即可。
    static func liveWindowCandidates(
        identities: [CGWindowID: WindowIdentity],
        myBundleID: String,
        ignoredBundleIDs: Set<String>
    ) -> [WindowCandidate] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var bundleIDByPID: [pid_t: String] = [:]
        var candidates: [WindowCandidate] = []
        for info in infos {
            guard let number = info[kCGWindowNumber as String] as? NSNumber else { continue }
            let windowID = CGWindowID(number.uint32Value)
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            // 弹出层（下拉菜单、右键菜单、菜单栏菜单）系统记在 101/102 层。
            // 它们也是用户想截的东西——点一下就该截到它，而不是它背后那层窗口。
            let isPopup = (101...102).contains(layer)
            guard isPopup || (0...20).contains(layer) else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            guard alpha > 0.05 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            guard bounds.width >= 60, bounds.height >= (isPopup ? 12 : 40) else { continue }
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard pid > 0 else { continue }

            let identity = identities[windowID]
            let bundleID: String
            if let identity {
                bundleID = identity.bundleID
            } else {
                // 身份表里没有的窗口（刚弹出来的）：退到进程号反查。
                if let cached = bundleIDByPID[pid] {
                    bundleID = cached
                } else {
                    let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
                    bundleIDByPID[pid] = resolved
                    bundleID = resolved
                }
            }
            guard !bundleID.isEmpty,
                  bundleID != myBundleID,
                  !ignoredBundleIDs.contains(bundleID) else { continue }
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let source = CaptureSource(
                bundleIdentifier: bundleID,
                applicationName: identity?.applicationName ?? ownerName,
                windowTitle: identity?.title,
                processID: pid
            )
            var candidate = WindowCandidate(id: windowID, source: source, cgFrame: bounds)
            candidate.isPopup = isPopup
            candidates.append(candidate)
        }
        return candidates
    }

    /// 现查 ScreenCaptureKit 清单，把窗口 ID 解析成应用身份。
    static func resolveWindowIdentities(
        from content: SCShareableContent
    ) -> [CGWindowID: WindowIdentity] {
        var map: [CGWindowID: WindowIdentity] = [:]
        for window in content.windows {
            guard let app = window.owningApplication else { continue }
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            map[window.windowID] = WindowIdentity(
                bundleID: app.bundleIdentifier ?? "",
                applicationName: app.applicationName,
                title: (title?.isEmpty == false) ? title : nil,
                processID: app.processID
            )
        }
        return map
    }

    /// 抓定格帧（每屏一张）+ 窗口身份表。
    ///
    /// 定格帧必须排除 Rune 自己的窗口（贴图、素材库、提示条），否则画面里
    /// 会烤进我们自己的界面。排除靠 SCShareableContent 里的窗口对象，而那份
    /// 清单是保温缓存（最长 30 秒旧）：这段时间里新开出来的 Rune 窗口还不在
    /// 里面，所以先用 CGWindowList 现查一遍自己的在屏窗口，缺了就强制刷新清单。
    private func freezeScreen() async -> FrozenScreen {
        let myBundleID = Bundle.main.bundleIdentifier ?? ""
        guard var content = (try? await freezeEngine.shareableContent())?.content else {
            return FrozenScreen()
        }
        if !Self.ownOnScreenWindowsAreCovered(by: content) {
            if let refreshed = (try? await freezeEngine.refreshShareableContent())?.content {
                content = refreshed
            }
        }

        let ownApps = content.applications.filter { $0.bundleIdentifier == myBundleID }
        let ownWindows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == myBundleID
        }

        var result = FrozenScreen()
        result.identities = Self.resolveWindowIdentities(from: content)
        // 整个应用在清单里 = 之后新建的窗口也会被排除；否则必须每个在屏窗口都点到名。
        result.excludesSelf = !ownApps.isEmpty
            || Self.ownOnScreenWindowsAreCovered(by: content)
        guard result.excludesSelf else {
            // 一帧都不给：带着我们自己界面的定格帧会连蒙层一起烤进成片，
            // 宁可让浮层显示实况、成片回头现抓。
            Self.logger.error("Selection freeze skipped: Rune windows are not all excludable")
            return result
        }
        for display in content.displays {
            // 两条排除路径：Rune 在应用清单里就整个应用排除（连之后新建的窗口
            // 一起排除）；否则点名排除它的各个窗口。
            let filter: SCContentFilter
            if !ownApps.isEmpty {
                filter = SCContentFilter(
                    display: display,
                    excludingApplications: ownApps,
                    exceptingWindows: []
                )
            } else {
                filter = SCContentFilter(display: display, excludingWindows: ownWindows)
            }

            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(filter.contentRect.width * scale)
            config.height = Int(filter.contentRect.height * scale)
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            if let img = try? await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config
            ) {
                result.frames[display.displayID] = img
            }
        }
        return result
    }

    /// Rune 自己在屏幕上的窗口是不是都在这份清单里（看得见、有面积的才算）。
    /// 没有自己的在屏窗口时自然算"都在"。
    private static func ownOnScreenWindowsAreCovered(by content: SCShareableContent) -> Bool {
        let listed = Set(content.windows.map(\.windowID))
        return ownVisibleWindowIDs().isSubset(of: listed)
    }

    private static func ownVisibleWindowIDs() -> Set<CGWindowID> {
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        let myPID = ProcessInfo.processInfo.processIdentifier
        var ids: Set<CGWindowID> = []
        for info in infos {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid == myPID,
                  let number = (info[kCGWindowNumber as String] as? NSNumber),
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width * bounds.height >= 64 else { continue }
            ids.insert(CGWindowID(number.uint32Value))
        }
        return ids
    }

    /// 定格结果落到状态位和各屏视图上。
    private func applyFrozenState(_ frozen: FrozenScreen) {
        frozenFramesByDisplay = frozen.frames
        // 帧存在且确认不含我们自己的窗口才可信（见 freezeScreen 的 excludesSelf）。
        frozenFramesExcludedSelf = frozen.excludesSelf && !frozen.frames.isEmpty
        windowIdentities = frozen.identities
        let screenNumberKey = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        for (screen, view) in selectionViews {
            let displayID = (screen.deviceDescription[screenNumberKey] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) } ?? 0
            view.updateFrozenFrame(frozen.frames[displayID])
        }
    }

    /// 抓定格帧落到界面上，并记下定格那一刻开着的弹出层（见 frozenPopups）。
    private func freezeScreenRememberingPopups() async -> FrozenScreen {
        let frozen = await freezeScreen()
        applyFrozenState(frozen)
        frozenPopups = liveCandidates().filter(\.isPopup)
        return frozen
    }

    /// 此刻活着的窗口（系统窗口清单，从前往后）。
    private func liveCandidates() -> [WindowCandidate] {
        Self.liveWindowCandidates(
            identities: windowIdentities,
            myBundleID: Bundle.main.bundleIdentifier ?? "",
            ignoredBundleIDs: Self.ignoredSystemBundleIDs
        )
    }

    /// 回填给各屏视图的候选：定格时的弹出层排最前（它们本来就盖在所有窗口
    /// 上面），后面接此刻活着的普通窗口。定格之后新冒出来的弹出层不要——
    /// 浮层盖着全屏，用户根本看不见它。
    private func currentWindowCandidates() -> [WindowCandidate] {
        frozenPopups + liveCandidates().filter { !$0.isPopup }
    }

    /// 把窗口候选换算成各屏局部坐标后回填。
    private func applyWindowCandidates(
        _ candidates: [WindowCandidate],
        to views: [(screen: NSScreen, view: SelectionView)]
    ) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        for (screen, view) in views {
            // cgFrame → AppKit 全局（y=主屏高−cgMaxY）→ 减本屏原点
            let localWindows = candidates.compactMap { candidate -> WindowCandidate? in
                var c = candidate
                let appKitGlobal = CGRect(
                    x: candidate.cgFrame.minX,
                    y: primaryHeight - candidate.cgFrame.maxY,
                    width: candidate.cgFrame.width,
                    height: candidate.cgFrame.height
                )
                c.localRect = appKitGlobal.offsetBy(
                    dx: -screen.frame.origin.x, dy: -screen.frame.origin.y
                )
                let localScreenBounds = CGRect(origin: .zero, size: screen.frame.size)
                guard !c.localRect.intersection(localScreenBounds).isNull else { return nil }
                return c
            }
            view.updateWindowCandidates(localWindows)
        }
    }

    // MARK: - 窗口清单周期刷新

    /// 唤醒截图之后，用户完全可能再打开一个窗口、弹一个菜单。
    /// 清单只抓一次的话，这些新窗口就永远认不出来（会退化成认后面那层旧窗口）。
    ///
    /// CGWindowList 现查一次只要一两毫秒，可以一直开着；
    /// 只有出现「身份表里没见过的新窗口」时，才去动 ScreenCaptureKit
    /// 那份慢查询来解析它的应用归属。
    private func startWindowRefresh() {
        windowRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshWindowCandidates()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        windowRefreshTimer = timer
    }

    private func refreshWindowCandidates() async {
        guard !overlayWindows.isEmpty, !selectionViews.isEmpty else { return }
        let myBundleID = Bundle.main.bundleIdentifier ?? ""
        var candidates = Self.liveWindowCandidates(
            identities: windowIdentities,
            myBundleID: myBundleID,
            ignoredBundleIDs: Self.ignoredSystemBundleIDs
        )
        // 身份对不上（窗口 ID 被系统回收后复用给别的窗口）也要重新解析。
        // 弹出层（菜单）不参与：它们本来就不进 ScreenCaptureKit 的清单，
        // 按进程号认应用就够了，否则菜单开着的时候每拍都会白查一次慢清单。
        let stale = candidates.contains { candidate in
            guard !candidate.isPopup else { return false }
            guard let known = windowIdentities[candidate.id] else { return true }
            return known.processID != (candidate.source?.processID ?? known.processID)
        }
        if stale {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            ) else { return }
            windowIdentities = Self.resolveWindowIdentities(from: content)
            candidates = Self.liveWindowCandidates(
                identities: windowIdentities,
                myBundleID: myBundleID,
                ignoredBundleIDs: Self.ignoredSystemBundleIDs
            )
        }
        applyWindowCandidates(
            frozenPopups + candidates.filter { !$0.isPopup },
            to: selectionViews
        )
    }


    // MARK: - 快门签名（选区完成）

    /// 光圈收缩 + 一次触感白色脉冲：ADA "Delight" 的签名动效。
    /// reduce-motion 跳过；脉冲层挂浮层面板的 contentView layer。
    private func fireShutterPulse(in rect: CGRect, on screen: NSScreen) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduceMotion else { return }

        guard let window = overlayWindows.first,
              let host = window.contentView else { return }

        let inset = rect.insetBy(dx: -3, dy: -3)
        let pulse = CAShapeLayer()
        pulse.fillColor = NSColor.clear.cgColor
        pulse.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        pulse.lineWidth = 1.6
        pulse.frame = inset
        pulse.path = CGPath(
            roundedRect: pulse.bounds,
            cornerWidth: 12,
            cornerHeight: 12,
            transform: nil
        )
        if host.layer == nil { host.wantsLayer = true }
        host.layer!.addSublayer(pulse)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 1.045
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.88
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.64
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = true
        pulse.add(group, forKey: "shutterPulse")
    }

    private func finishSelection(
        rect: CGRect,
        screen: NSScreen,
        source: CaptureSource?,
        optionHeld: Bool
    ) {
        defer { selectedMode = .region }
        NSCursor.pop()

        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height

        let globalX = screen.frame.origin.x + rect.origin.x
        let globalY = primaryHeight - (screen.frame.origin.y + rect.origin.y + rect.height)

        let pointsRect = CGRect(
            x: globalX,
            y: globalY,
            width: rect.width,
            height: rect.height
        )

        // deviceDescription 里存的是 NSNumber，直接 as? CGDirectDisplayID 会失败
        let screenNumberKey = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        let displayID = (screen.deviceDescription[screenNumberKey] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
        let selection = RegionSelection(
            pointsRect: pointsRect,
            scaleFactor: screen.backingScaleFactor,
            displayID: displayID,
            windowID: nil,
            source: source ?? frontmostSource,
            togglesQuickCopy: optionHeld,
            frozenFrame: frozenFramesExcludedSelf ? frozenFramesByDisplay[displayID] : nil,
            mode: selectedMode
        )

        completeSelection(
            selection,
            shutterRect: rect,
            on: screen
        )
    }

    /// 单击命中窗口：整窗捕获（走 SCK desktopIndependentWindow，不带阴影）。
    /// 点中的是弹出层（菜单）时不现抓窗口：这类窗口一有风吹草动就没了，
    /// 成片取选区时的定格帧——那就是用户点下去时看到的东西。
    private func finishWindowSelection(
        candidate: WindowCandidate,
        screen: NSScreen,
        optionHeld: Bool
    ) {
        NSCursor.pop()

        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let rect = candidate.localRect
        let globalX = screen.frame.origin.x + rect.origin.x
        let globalY = primaryHeight - (screen.frame.origin.y + rect.origin.y + rect.height)
        let pointsRect = CGRect(x: globalX, y: globalY, width: rect.width, height: rect.height)

        let screenNumberKey = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
        let displayID = (screen.deviceDescription[screenNumberKey] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
        let selection = RegionSelection(
            pointsRect: pointsRect,
            scaleFactor: screen.backingScaleFactor,
            displayID: displayID,
            windowID: candidate.isPopup ? nil : candidate.id,
            source: candidate.source,
            togglesQuickCopy: optionHeld,
            frozenFrame: frozenFramesExcludedSelf ? frozenFramesByDisplay[displayID] : nil,
            mode: selectedMode
        )

        completeSelection(selection, shutterRect: nil, on: screen)
    }

    /// 先让选区蒙层真正退出窗口服务器，再恢复截图流程。
    ///
    /// 旧逻辑为了保留快门脉冲，延迟 80ms 才 `orderOut`，却立刻恢复
    /// continuation；定格帧尚未回填时，后续实拍会偶发把灰色遮罩一起抓进去。
    /// 这里把“WindowServer 已确认退场”变成恢复捕获的硬前置条件。
    private func completeSelection(
        _ selection: RegionSelection,
        shutterRect: CGRect?,
        on screen: NSScreen
    ) {
        guard let pendingContinuation = continuation else { return }
        continuation = nil

        if let shutterRect {
            fireShutterPulse(in: shutterRect, on: screen)
        }

        Task { @MainActor [weak self] in
            if shutterRect != nil,
               !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                try? await Task.sleep(for: .milliseconds(80))
            }

            let retiredWindowIDs = self?.closeOverlays() ?? []
            CATransaction.flush()

            // 不再猜固定延时：直接确认所有选区窗已经从 WindowServer 的屏幕
            // 窗口列表消失，再额外让出一帧给合成器，后续实拍获得硬保证。
            await Self.waitForWindowServerToRetire(retiredWindowIDs)
            pendingContinuation.resume(returning: selection)
        }
    }

    private func cancelSelection() {
        NSCursor.pop()
        closeOverlays()
        continuation?.resume(returning: nil)
        continuation = nil
    }

    @discardableResult
    private func closeOverlays() -> Set<CGWindowID> {
        windowRefreshTimer?.invalidate()
        windowRefreshTimer = nil
        selectionViews.removeAll()
        frozenPopups = []
        let windowIDs = Set(overlayWindows.map { CGWindowID($0.windowNumber) })
        for window in overlayWindows {
            window.orderOut(nil)
        }
        overlayWindows.removeAll()
        return windowIDs
    }

    private static func waitForWindowServerToRetire(_ windowIDs: Set<CGWindowID>) async {
        guard !windowIDs.isEmpty else { return }
        for _ in 0..<12 {
            let visibleWindows = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[CFString: Any]] ?? []
            let visibleIDs = Set(visibleWindows.compactMap { info in
                (info[kCGWindowNumber] as? NSNumber).map {
                    CGWindowID($0.uint32Value)
                }
            })
            if windowIDs.isDisjoint(with: visibleIDs) {
                try? await Task.sleep(for: .milliseconds(16))
                return
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }
}

// MARK: - Custom Crosshair "+" Cursor (matches macOS screenshot tool)

@MainActor
final class CrosshairCursor {
    static let shared = CrosshairCursor()

    func makeCursor() -> NSCursor {
        let size: CGFloat = 40
        let center = size / 2
        let lineLength: CGFloat = 16
        let gap: CGFloat = 4

        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()

        NSGraphicsContext.current?.shouldAntialias = true

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.shadowBlurRadius = 1.5
        shadow.set()

        NSColor.white.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round

        // Horizontal line (left segment)
        path.move(to: NSPoint(x: center - lineLength, y: center))
        path.line(to: NSPoint(x: center - gap, y: center))
        // Horizontal line (right segment)
        path.move(to: NSPoint(x: center + gap, y: center))
        path.line(to: NSPoint(x: center + lineLength, y: center))
        // Vertical line (bottom segment)
        path.move(to: NSPoint(x: center, y: center - lineLength))
        path.line(to: NSPoint(x: center, y: center - gap))
        // Vertical line (top segment)
        path.move(to: NSPoint(x: center, y: center + gap))
        path.line(to: NSPoint(x: center, y: center + lineLength))

        path.stroke()

        // Draw center "+" cross
        let plusPath = NSBezierPath()
        plusPath.lineWidth = 1.5
        plusPath.lineCapStyle = .round
        let plusSize: CGFloat = 2.5
        plusPath.move(to: NSPoint(x: center - plusSize, y: center))
        plusPath.line(to: NSPoint(x: center + plusSize, y: center))
        plusPath.move(to: NSPoint(x: center, y: center - plusSize))
        plusPath.line(to: NSPoint(x: center, y: center + plusSize))
        plusPath.stroke()

        image.unlockFocus()

        return NSCursor(image: image, hotSpot: NSPoint(x: center, y: center))
    }
}

// MARK: - Overlay Panel (prevents AppKit cursor resets)

/// 选区浮层：不激活应用的面板（nonactivating panel）。
///
/// 它照样能当 key window 收键盘（Esc 取消、方向键微调、回车确认都不受影响），
/// 但 Rune 全程不抢前台——前台应用还是用户原来那个，他开着的下拉菜单、
/// 浮窗不会被系统收掉，长图也才有活着的窗口可滚。
/// 以前这里先 `NSApp.activate` 再出键：系统一换前台应用就把真菜单收了，
/// 用户看到的就是"一按截图菜单就没了"。
private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cursorUpdate(with event: NSEvent) {
        // Swallow cursor updates — we manage the cursor ourselves in SelectionView
    }
}

// MARK: - Selection View

private final class SelectionView: NSView {
    private struct ElementHover {
        let localRect: CGRect
        let source: CaptureSource
    }

    /// 模式条（飞书同款）：只在一块屏上画，位置与内容由覆盖层下发。
    /// 画在浮层自己的视图里，拖框起点落在条上时也只切换模式、不吃掉拖拽。
    var modeBarRect: CGRect?
    /// 当前选中的模式
    var selectedMode: CaptureMode = .region
    /// 点中模式条时的回调
    var onModePick: ((CaptureMode) -> Void)?

    private var dragStart: NSPoint?
    private var dragCurrent: NSPoint?
    private var mouseLocation: NSPoint?
    private var trackingArea: NSTrackingArea?
    private let screen: NSScreen
    private let fallbackSource: CaptureSource?
    /// 定格帧（选区背景）。界面先弹出、此帧后台抓完回填。
    private var frozenFrame: CGImage?
    private let crosshairCursor: NSCursor
    /// 区域+窗口+全屏合并：本屏候选窗口（局部坐标）。数组顺序=前到后，命中取第一个。
    /// 界面先弹出、清单后台抓完回填。
    private var windows: [WindowCandidate]
    /// 当前悬停命中的窗口（画高亮；单击=截整窗）
    private var hoveredWindow: WindowCandidate?
    private var hoveredElement: ElementHover?
    /// mouseDown 后悬停态会清空，但单击确认仍需记住按下时命中的界面区域。
    private var pressedElement: ElementHover?
    private var elementDetectionTask: Task<Void, Never>?
    /// 拖到屏幕边缘 8pt 内自动贴边（系统截图工具同款手感），
    /// 配合近全屏贴齐让"拖满全屏"一次到位。
    private static let edgeMagnetRadius: CGFloat = 8
    /// 回调里的 Bool = 松手那一刻是否按着 ⌥（见 optionKeyHeld）。
    private let onSelect: (CGRect, CaptureSource?, Bool) -> Void
    private let onSelectWindow: (WindowCandidate, Bool) -> Void
    private let onCancel: () -> Void

    /// M1 §3.4 状态机：驱动选区流程（比例轮换、方向键微调、确认、取消）。
    /// 用 CaptureKit 的 CaptureStateMachine（纯值类型，可独立测试）。
    private var machine = CaptureStateMachine()

    init(
        screen: NSScreen,
        frozenFrame: CGImage?,
        windows: [WindowCandidate],
        fallbackSource: CaptureSource?,
        cursor: NSCursor,
        onSelect: @escaping (CGRect, CaptureSource?, Bool) -> Void,
        onSelectWindow: @escaping (WindowCandidate, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.screen = screen
        self.frozenFrame = frozenFrame
        self.windows = windows
        self.fallbackSource = fallbackSource
        self.crosshairCursor = cursor
        self.onSelect = onSelect
        self.onSelectWindow = onSelectWindow
        self.onCancel = onCancel
        super.init(frame: screen.frame)
    }

    /// 后台抓完定格帧后回填（界面已可交互，只是背景从"实时"换成"定格"）。
    func updateFrozenFrame(_ image: CGImage?) {
        frozenFrame = image
        needsDisplay = true
    }

    /// 后台抓完窗口清单后回填（悬停识别随后生效）。
    func updateWindowCandidates(_ candidates: [WindowCandidate]) {
        windows = candidates
        if dragStart == nil, let m = mouseLocation {
            hoveredWindow = hitWindow(at: m)
            scheduleElementDetection(at: m)
        }
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    /// 热键触发时 Rune 还是后台应用，而覆盖层刻意只 orderFront 不激活（保住
    /// 用户开着的菜单进冻结帧）。未激活应用的窗口第一下点击会被系统拿去激活、
    /// 不派发给视图——表现为"必须点两下"。这里让第一下点击照常激活的同时
    /// 直接送达视图，选区立即开始（与 ConfirmCanvasView 同一配方）。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: crosshairCursor)
        crosshairCursor.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        crosshairCursor.set()
    }

    // MARK: - Drawing

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        // M1 §3.3：先画冻结帧（若有），使选区时屏幕内容冻结不变。
        if let frozenFrame, let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.interpolationQuality = .none
            ctx.draw(frozenFrame, in: bounds)
            ctx.restoreGState()
        }

        // 在冻结帧之上画半透明遮罩（无冻结帧时遮罩更浓，作为回退）
        let maskAlpha: CGFloat = (frozenFrame != nil) ? 0.2 : 0.3
        NSColor.black.withAlphaComponent(maskAlpha).setFill()
        bounds.fill()

        if let start = dragStart, let current = dragCurrent {
            drawSelection(start: start, current: current)
        } else {
            // 区域+窗口+全屏合并：悬停命中窗口=窗口高亮；空白处=全屏预告
            if let element = hoveredElement {
                drawHighlight(
                    rect: element.localRect,
                    isWindow: true,
                    sourceName: "\(element.source.applicationName) · 界面区域"
                )
            } else if let hovered = hoveredWindow ?? mouseLocation.flatMap({ hitWindow(at: $0) }) {
                hoveredWindow = hovered
                drawHighlight(
                    rect: hovered.localRect,
                    isWindow: true,
                    sourceName: hovered.source?.applicationName
                )
            } else if mouseLocation != nil {
                drawHighlight(
                    rect: bounds.insetBy(dx: 3, dy: 3),
                    isWindow: false,
                    sourceName: nil
                )
            }
            if let mouse = mouseLocation {
                drawGuideLines(at: mouse)
            }
            drawHint()
        }

        // 放大镜（飞书 amplifier 同款）：悬停和拖拽全程跟随，看清单像素并取色
        if let mouse = mouseLocation {
            drawMagnifier(at: mouse)
        }

        // 模式条画在最上层，不被放大镜或选区盖住
        if let modeBarRect, let ctx = NSGraphicsContext.current?.cgContext {
            CaptureModeBar(rect: modeBarRect, current: selectedMode).draw(in: ctx)
        }
    }

    // MARK: - 放大镜 + 取色

    private static let magnifierSide: CGFloat = 96
    private static let magnifierZoom: CGFloat = 10

    /// 鼠标附近的像素放大窗：中心十字线 + 当前像素的 RGB 十六进制，
    /// 按 C 键把颜色复制走。无冻结帧时只显示十字与占位。
    private func drawMagnifier(at point: NSPoint) {
        // 没有定格帧就没有可信的像素可放大：整个放大镜不画。
        // 抓不到帧是有意为之（宁可不给，也不能把浮层自己的蒙版拍进去），
        // 这时候留一个空灰框、或一个飘在光标旁边的十字线，都像是坏了。
        guard frozenFrame != nil else { return }
        let side = Self.magnifierSide
        let gap: CGFloat = 14

        var origin = NSPoint(x: point.x + gap, y: point.y + gap)
        if origin.x + side > bounds.maxX {
            origin.x = point.x - gap - side
        }
        if origin.y + side > bounds.maxY {
            origin.y = point.y - gap - side
        }
        let box = CGRect(origin: origin, size: NSSize(width: side, height: side))

        if let ctx = NSGraphicsContext.current?.cgContext {
            NSColor.black.withAlphaComponent(0.82).setFill()
            NSBezierPath(roundedRect: box.insetBy(dx: -1.5, dy: -1.5), xRadius: 10, yRadius: 10).fill()

            // 从冻结帧裁出放大区域（interpolation 关掉，像素颗粒清晰可辨）
            if let frame = frozenFrame {
                let scale: CGFloat = screen.backingScaleFactor
                let frameWidth: CGFloat = CGFloat(frame.width)
                let frameHeight: CGFloat = CGFloat(frame.height)
                let sampleSide: CGFloat = side / Self.magnifierZoom * scale
                let centerX: CGFloat = point.x * scale
                let centerY: CGFloat = point.y * scale
                let crop = CGRect(
                    x: centerX - sampleSide / 2,
                    y: frameHeight - centerY - sampleSide / 2,
                    width: sampleSide,
                    height: sampleSide
                ).intersection(CGRect(x: 0, y: 0, width: frameWidth, height: frameHeight))
                if !crop.isNull, crop.width > 0, crop.height > 0,
                   let sampled = frame.cropping(to: crop) {
                    // 视图 y-up、CGImage y-down：这里**不需要**再翻转。
                    // CGContext.draw 会把图像的第一行放到矩形顶部，视图里矩形的顶边
                    // 就是屏幕上方——而裁切区本来就是按屏幕坐标算好的（image y 与
                    // 屏幕 y 同向），所以直接画就是正的。
                    // 此前多翻了一次：既把画面上下颠倒，又让这一笔整个画不出来，
                    // 放大镜只剩一个黑色空框。
                    ctx.saveGState()
                    ctx.interpolationQuality = .none
                    ctx.draw(sampled, in: CGRect(origin: origin, size: box.size))
                    ctx.restoreGState()
                }
            }

            // 中心十字线（中心留 3pt 空隙不遮住取样点）
            NSColor.white.withAlphaComponent(0.9).setStroke()
            let cross = NSBezierPath()
            cross.lineWidth = 1
            cross.move(to: NSPoint(x: box.midX, y: box.minY + 6))
            cross.line(to: NSPoint(x: box.midX, y: box.midY - 3))
            cross.move(to: NSPoint(x: box.midX, y: box.midY + 3))
            cross.line(to: NSPoint(x: box.midX, y: box.maxY - 6))
            cross.move(to: NSPoint(x: box.minX + 6, y: box.midY))
            cross.line(to: NSPoint(x: box.midX - 3, y: box.midY))
            cross.move(to: NSPoint(x: box.midX + 3, y: box.midY))
            cross.line(to: NSPoint(x: box.maxX - 6, y: box.midY))
            cross.stroke()
        }

        // 取色信息条：坐标 + RGB/HEX + 复制提示
        // 飞书同款：默认显示 RGB，按住 Shift 切 HEX，⌘⌥ 直接复制色值。
        let color = colorUnderMagnifier(at: point)
        let rgb: (r: Int, g: Int, b: Int)? = color.map {
            (Int($0.redComponent * 255), Int($0.greenComponent * 255), Int($0.blueComponent * 255))
        }
        let hex = rgb.map { String(format: "#%02X%02X%02X", $0.r, $0.g, $0.b) } ?? "——"
        let showsHex = NSEvent.modifierFlags.contains(.shift)
        let colorText: String = {
            guard let rgb else { return "——" }
            if showsHex { return "HEX \(hex)" }
            return "RGB \(rgb.r),\(rgb.g),\(rgb.b)"
        }()
        let displayPoint = globalDisplayPoint(point)
        let label = "坐标 \(Int(displayPoint.x)), \(Int(displayPoint.y))　\(colorText)　⌘⌥ 复制" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: RuneFont.appKit(size: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let labelSize = label.size(withAttributes: attrs)
        var labelRect = CGRect(
            x: box.midX - labelSize.width / 2 - 8,
            y: box.minY - labelSize.height - 10,
            width: labelSize.width + 16,
            height: labelSize.height + 6
        )
        if labelRect.minY < bounds.minY {
            labelRect.origin.y = box.maxY + 6
        }
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: labelRect, xRadius: 5, yRadius: 5).fill()

        // 色板小方块让“复制的是什么颜色”一目了然
        if let color {
            let swatch = CGRect(
                x: labelRect.minX + 8,
                y: labelRect.midY - 5,
                width: 10,
                height: 10
            )
            color.setFill()
            NSBezierPath(roundedRect: swatch, xRadius: 2, yRadius: 2).fill()
            NSColor.white.withAlphaComponent(0.6).setStroke()
            let swatchBorder = NSBezierPath(roundedRect: swatch, xRadius: 2, yRadius: 2)
            swatchBorder.lineWidth = 1
            swatchBorder.stroke()
            label.draw(at: NSPoint(x: labelRect.minX + 24, y: labelRect.minY + 3), withAttributes: attrs)
        } else {
            label.draw(at: NSPoint(x: labelRect.minX + 8, y: labelRect.minY + 3), withAttributes: attrs)
        }
    }

    /// 屏幕坐标（CG 全局坐标，左上原点）——与 rune 其它地方（选区矩形）同一套口径。
    /// 浮层窗口铺满整块屏，视图原点即该屏的 AppKit 原点。
    private func globalDisplayPoint(_ local: NSPoint) -> CGPoint {
        let globalAppKit = NSPoint(
            x: screen.frame.origin.x + local.x,
            y: screen.frame.origin.y + local.y
        )
        let primary = NSScreen.screens.first ?? screen
        return CGPoint(
            x: globalAppKit.x - primary.frame.origin.x,
            y: primary.frame.maxY - globalAppKit.y
        )
    }

    /// 读取放大镜中心点在冻结帧上的像素颜色（1×1 裁剪 + 位图回读）。
    private func colorUnderMagnifier(at point: NSPoint) -> NSColor? {
        guard let frame = frozenFrame else { return nil }
        let scale: CGFloat = screen.backingScaleFactor
        let frameWidth: CGFloat = CGFloat(frame.width)
        let frameHeight: CGFloat = CGFloat(frame.height)
        let pixelX: CGFloat = min(max(point.x * scale - 0.5, 0), frameWidth - 1)
        let pixelY: CGFloat = min(max(frameHeight - point.y * scale - 0.5, 0), frameHeight - 1)
        let crop = CGRect(x: pixelX, y: pixelY, width: 1, height: 1)
        guard !crop.isNull, let pixel = frame.cropping(to: crop) else { return nil }

        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 4, alignment: 4)
        defer { buffer.deallocate() }
        memset(buffer, 0, 4)
        guard let ctx = CGContext(
            data: buffer,
            width: 1, height: 1,
            bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        return NSColor(
            srgbRed: CGFloat(bytes[0]) / 255,
            green: CGFloat(bytes[1]) / 255,
            blue: CGFloat(bytes[2]) / 255,
            alpha: 1
        )
    }

    /// 悬停高亮：窗口=挖空遮罩+光谱细边；全屏=整屏光谱细边（不用挖空）。
    /// 标签统一画在矩形上方（放不下挪下方）。
    private func drawHighlight(
        rect: CGRect,
        isWindow: Bool,
        sourceName: String?
    ) {
        if isWindow {
            // 遮罩挖空窗口区域（窗口内保持清晰）
            let maskPath = NSBezierPath(rect: bounds)
            maskPath.append(NSBezierPath(rect: rect))
            maskPath.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.25).setFill()
            maskPath.fill()
        }

        drawSpectralBorder(rect, lineWidth: isWindow ? 2 : 1.5)

        // 标签：尺寸（物理像素）+ 单击提示
        let w = Int(rect.width * screen.backingScaleFactor)
        let h = Int(rect.height * screen.backingScaleFactor)
        let prefix = isWindow ? (sourceName ?? "窗口") : "屏幕"
        let action = isWindow ? "单击截取窗口" : "单击截取全屏"
        let label = "\(prefix) · \(w) × \(h) · \(action)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: RuneFont.appKit(size: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let labelSize = label.size(withAttributes: attrs)
        var labelRect = CGRect(
            x: rect.midX - labelSize.width / 2 - 8,
            y: rect.maxY + 10,
            width: labelSize.width + 16,
            height: labelSize.height + 6
        )
        // 标签超出屏幕顶部时挪到矩形内底部
        if labelRect.maxY > bounds.maxY {
            labelRect.origin.y = rect.minY + 10
        }
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: labelRect, xRadius: 5, yRadius: 5).fill()
        label.draw(at: NSPoint(x: labelRect.minX + 8, y: labelRect.minY + 3), withAttributes: attrs)
    }

    /// 底部操作提示（拖拽开始前显示）：三种用法 + 取消方式。
    private func drawHint() {
        let hint = "单击窗口＝截整窗　·　点桌面空白＝截全屏　·　拖拽＝自定义区域　·　C / ⌘⌥＝复制颜色　·　Esc/右键＝取消" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: RuneFont.appKit(size: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = hint.size(withAttributes: attrs)
        let rect = CGRect(
            x: bounds.midX - size.width / 2 - 12,
            y: bounds.minY + 64,
            width: size.width + 24,
            height: size.height + 8
        )
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
        hint.draw(at: NSPoint(x: rect.minX + 12, y: rect.minY + 4), withAttributes: attrs)
    }

    private func drawGuideLines(at point: NSPoint) {
        let lineColor = NSColor.white.withAlphaComponent(0.4)
        lineColor.setStroke()

        let path = NSBezierPath()
        path.lineWidth = 0.5

        // Vertical guide line
        path.move(to: NSPoint(x: point.x, y: bounds.minY))
        path.line(to: NSPoint(x: point.x, y: bounds.maxY))

        // Horizontal guide line
        path.move(to: NSPoint(x: bounds.minX, y: point.y))
        path.line(to: NSPoint(x: bounds.maxX, y: point.y))

        path.stroke()
    }

    private func drawSelection(start: NSPoint, current: NSPoint) {
        // 预览与最终结果共用同一套规范几何（钳制+磁吸+近全屏贴齐），所见即所得
        let selectionRect = SelectionGeometry.fullScreenSnapped(
            rectFromPoints(start, current),
            in: bounds
        )
        guard selectionRect.width > 2, selectionRect.height > 2 else { return }

        // M1 §3.3：遮罩覆盖选区外区域（even-odd 规则挖空选区），让选区内显示冻结帧。
        let maskPath = NSBezierPath(rect: bounds)
        maskPath.append(NSBezierPath(rect: selectionRect))
        maskPath.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.3).setFill()
        maskPath.fill()

        // 选区边框沿用 Rune 的冷暖分段光谱语义。
        drawSpectralBorder(selectionRect, lineWidth: 1.5)

        // 尺寸提示标签（含当前比例模式，让用户看到 Tab 切换效果）
        let w = Int(selectionRect.width * screen.backingScaleFactor)
        let h = Int(selectionRect.height * screen.backingScaleFactor)
        let ratioText: String = {
            switch machine.aspectRatioMode {
            case .free: return ""
            case .ratio1_1: return "  (1:1)"
            case .ratio3_4: return "  (3:4)"
            case .ratio16_9: return "  (16:9)"
            }
        }()
        let label = "\(w) × \(h)\(ratioText)\(flowHint())" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: RuneFont.appKit(size: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let labelSize = label.size(withAttributes: attrs)
        let labelRect = CGRect(
            x: selectionRect.midX - labelSize.width / 2 - 6,
            y: selectionRect.minY - labelSize.height - 8,
            width: labelSize.width + 12,
            height: labelSize.height + 4
        )
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: labelRect, xRadius: 4, yRadius: 4).fill()
        label.draw(at: NSPoint(x: labelRect.minX + 6, y: labelRect.minY + 2), withAttributes: attrs)
    }

    /// 只在按住 ⌥ 时才提示——平时不占地方，一按住就告诉你松手会发生什么。
    private func flowHint() -> String {
        guard optionKeyHeld else { return "" }
        return AppPreferences.captureFlow == .quickCopy ? "  ⌥ 打开确认台" : "  ⌥ 直接复制"
    }

    /// 不使用粗重圆角或整圈霓虹：左下是冷色，右上是暖色，像薄玻璃的折射边。
    private func drawSpectralBorder(_ rect: CGRect, lineWidth: CGFloat) {
        let inset = rect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)

        NSColor.white.withAlphaComponent(0.20).setStroke()
        let foundation = NSBezierPath(rect: inset)
        foundation.lineWidth = 0.5
        foundation.stroke()

        let cool = NSBezierPath()
        cool.move(to: NSPoint(x: inset.maxX, y: inset.minY))
        cool.line(to: NSPoint(x: inset.minX, y: inset.minY))
        cool.line(to: NSPoint(x: inset.minX, y: inset.maxY))
        cool.lineWidth = lineWidth
        RuneTheme.nsCyan.setStroke()
        cool.stroke()

        let warm = NSBezierPath()
        warm.move(to: NSPoint(x: inset.minX, y: inset.maxY))
        warm.line(to: NSPoint(x: inset.maxX, y: inset.maxY))
        warm.line(to: NSPoint(x: inset.maxX, y: inset.minY))
        warm.lineWidth = lineWidth
        RuneTheme.nsMagenta.setStroke()
        warm.stroke()

        let highlight = NSBezierPath()
        highlight.move(to: NSPoint(x: max(inset.midX, inset.maxX - 72), y: inset.maxY))
        highlight.line(to: NSPoint(x: inset.maxX, y: inset.maxY))
        highlight.lineWidth = lineWidth
        RuneTheme.nsAmber.setStroke()
        highlight.stroke()
    }

    // MARK: - Mouse Events

    override func mouseEntered(with event: NSEvent) {
        crosshairCursor.set()
    }

    override func mouseMoved(with event: NSEvent) {
        crosshairCursor.set()
        mouseLocation = convert(event.locationInWindow, from: nil)
        // 区域+窗口合并：悬停识别窗口（未进入拖拽时）
        hoveredWindow = (dragStart == nil) ? hitWindow(at: mouseLocation!) : nil
        scheduleElementDetection(at: mouseLocation!)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        crosshairCursor.set()
        optionKeyHeld = event.modifierFlags.contains(.option)
        let loc = convert(event.locationInWindow, from: nil)
        // 模式条优先：点在条上只切换模式，不起拖拽（否则从条上起手会框选失败）
        if let modeBarRect,
           let picked = CaptureModeBar(rect: modeBarRect, current: selectedMode).mode(at: loc) {
            selectedMode = picked
            onModePick?(picked)
            needsDisplay = true
            return
        }
        pressedElement = hoveredElement
        dragStart = loc
        dragCurrent = loc
        mouseLocation = nil
        hoveredElement = nil
        elementDetectionTask?.cancel()
        // M1 §3.4：开始拖拽，通知状态机进入 selecting
        machine.reduce(.selectionBegan)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        crosshairCursor.set()
        guard let start = dragStart else { return }
        let raw = convert(event.locationInWindow, from: nil)
        // 幅度超过阈值才算明确的自定义拉取：小抖动不磁吸（否则贴边单击会被
        // 磁吸劫持成一条选区），幅度判定与"窗口高亮退场"用同一阈值。
        let isExplicitDrag = hypot(raw.x - start.x, raw.y - start.y) > 4
        var loc: NSPoint
        if isExplicitDrag {
            loc = SelectionGeometry.magnetized(
                raw, in: bounds, radius: Self.edgeMagnetRadius
            )
        } else {
            loc = SelectionGeometry.clamped(raw, to: bounds)
        }
        // M1 §3.3：若有比例约束，按 aspectRatioMode 调整 dragCurrent
        loc = SelectionGeometry.clamped(constrainToAspectRatio(loc), to: bounds)
        dragCurrent = loc
        // 拖出幅度超过阈值 → 明确是自定义拉取，窗口高亮退场
        if isExplicitDrag {
            hoveredWindow = nil
            pressedElement = nil
        }
        // 拖拽期间放大镜继续跟随（mouseDown 时清过 mouseLocation，这里回填）
        mouseLocation = loc
        machine.reduce(.selectionChanged)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = dragStart else { return }
        // 以事件自带的修饰键为准：Rune 不是前台应用时 NSEvent.modifierFlags
        // 这个"全局当前值"不一定跟着我们的窗口走。
        optionKeyHeld = event.modifierFlags.contains(.option)
        let rawEnd = convert(event.locationInWindow, from: nil)
        let rawRect = rectFromPoints(start, rawEnd)

        if rawRect.width > 3, rawRect.height > 3 {
            machine.reduce(.confirm)
            // 相邻双屏拖全屏框时松手点常甩到另一块屏：钳制+磁吸+近全屏贴齐，
            // 保证选区永远收敛在本屏内，不再触发"选区范围无效"。
            let rect = SelectionGeometry.selectionRect(
                from: start,
                to: rawEnd,
                in: bounds,
                magnetRadius: Self.edgeMagnetRadius
            )
            let center = CGPoint(x: rect.midX, y: rect.midY)
            onSelect(rect, hitWindow(at: center)?.source ?? fallbackSource, optionKeyHeld)
        } else if let element = pressedElement,
                  element.localRect.insetBy(dx: -2, dy: -2).contains(rawEnd) {
            machine.reduce(.confirm)
            onSelect(element.localRect, element.source, optionKeyHeld)
        } else if let hit = hitWindow(at: rawEnd) {
            // 区域+窗口+全屏合并：原地点击命中窗口 → 截整窗
            machine.reduce(.confirm)
            onSelectWindow(hit, optionKeyHeld)
        } else {
            // 原地点击未命中窗口 → 截整屏（点桌面=全屏，与其他家一致）
            machine.reduce(.confirm)
            onSelect(bounds, fallbackSource, optionKeyHeld)
        }
    }

    /// 右键 = 取消（与 Esc 等效）。
    override func rightMouseDown(with event: NSEvent) {
        machine.reduce(.cancel)
        onCancel()
    }

    /// 命中检测：候选按前到后排序，取第一个包含点的窗口。
    private func hitWindow(at point: NSPoint) -> WindowCandidate? {
        // 列表是从前到后排的 → 第一个命中的就是最上面那个。
        // 先按精确命中找：否则"前面那块小浮窗"会靠 2pt 的宽容抢走
        // 本来属于它后面大窗口的鼠标位置，看起来就是认错窗口。
        if let exact = windows.first(where: { $0.localRect.contains(point) }) {
            return exact
        }
        // 边界抖动（阴影、1–2px 的取整误差）时再放宽一点。
        return windows.first { $0.localRect.insetBy(dx: -2, dy: -2).contains(point) }
    }

    /// Snipaste 同类的界面元素识别：停稳约 70ms 后查询前台应用在该点暴露的
    /// 边界。查询放到后台，避免 Electron 等应用拖慢十字光标。
    private func scheduleElementDetection(at localPoint: CGPoint) {
        elementDetectionTask?.cancel()
        hoveredElement = nil
        guard dragStart == nil,
              AppPreferences.detectUIElements,
               UIElementDetector.isTrusted,
               let window = hitWindow(at: localPoint),
               // 弹出层（菜单）整个截，不在它里面再找界面元素。
               !window.isPopup,
               let processID = window.source?.processID,
              let source = window.source else { return }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cgPoint = CGPoint(
            x: screen.frame.minX + localPoint.x,
            y: primaryHeight - (screen.frame.minY + localPoint.y)
        )
        let cgWindowFrame = window.cgFrame

        elementDetectionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard !Task.isCancelled else { return }
            let candidate = await UIElementDetector.detect(
                at: cgPoint,
                processID: processID,
                inside: cgWindowFrame
            )
            guard !Task.isCancelled, let self, let candidate,
                  self.dragStart == nil,
                  let current = self.mouseLocation,
                  hypot(current.x - localPoint.x, current.y - localPoint.y) < 3 else { return }

            let appKitGlobal = CGRect(
                x: candidate.cgFrame.minX,
                y: primaryHeight - candidate.cgFrame.maxY,
                width: candidate.cgFrame.width,
                height: candidate.cgFrame.height
            )
            let localRect = appKitGlobal.offsetBy(
                dx: -self.screen.frame.minX,
                dy: -self.screen.frame.minY
            ).intersection(self.bounds)
            guard localRect.width >= 60, localRect.height >= 40 else { return }
            self.hoveredElement = ElementHover(localRect: localRect, source: source)
            self.needsDisplay = true
        }
    }

    /// 此刻是否按着 ⌥（只认事件自带的修饰键，见 mouseUp）。
    private(set) var optionKeyHeld = false

    /// ⌥ 按下/松开时立刻重画，让尺寸标签里的「⌥ 直接复制 / 打开确认台」提示
    /// 跟着修饰键实时出现和消失。
    override func flagsChanged(with event: NSEvent) {
        optionKeyHeld = event.modifierFlags.contains(.option)
        needsDisplay = true
    }

    /// M1 §3.4 键盘交互：Esc 取消、Tab 轮换比例、方向键微调选区、Enter 确认。
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:  // Esc → 取消
            machine.reduce(.cancel)
            onCancel()
        case 48:  // Tab → 轮换比例模式（free → 1:1 → 3:4 → 16:9）
            machine.reduce(.modeCycle)
            needsDisplay = true
        case 123, 124, 125, 126:  // 左右上下 → 微调选区（仅在已拖出选区时）
            nudgeSelection(by: event.keyCode)
        case 36:  // Enter → 确认选区
            confirmSelection()
        case 8:  // C / ⌘⌥C → 复制放大镜中心的颜色（飞书取色同款）
            copyMagnifierColor()
        default:
            break
        }
    }

    /// 把放大镜中心像素以十六进制写入剪贴板。
    private func copyMagnifierColor() {
        guard let point = mouseLocation,
              let color = colorUnderMagnifier(at: point) else { return }
        let hex = String(
            format: "#%02X%02X%02X",
            Int(color.redComponent * 255),
            Int(color.greenComponent * 255),
            Int(color.blueComponent * 255)
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(hex, forType: .string)
        ToastWindow.shared.show(
            title: "已复制颜色",
            message: hex,
            systemIcon: "eyedropper"
        )
    }

    /// 方向键微调 dragCurrent（每次 1 点）。微调是精细操作，只钳制不做磁吸。
    private func nudgeSelection(by keyCode: UInt16) {
        guard dragStart != nil, var cur = dragCurrent else { return }
        let step: CGFloat = 1.0
        switch keyCode {
        case 123: cur.x -= step  // 左
        case 124: cur.x += step  // 右
        case 125: cur.y -= step  // 下
        case 126: cur.y += step  // 上
        default: break
        }
        cur = SelectionGeometry.clamped(constrainToAspectRatio(cur), to: bounds)
        dragCurrent = cur
        machine.reduce(.adjustBegan)
        needsDisplay = true
    }

    /// Enter 确认：等同于 mouseUp 确认选区（同一套规范几何，含近全屏贴齐）。
    private func confirmSelection() {
        guard let start = dragStart, let end = dragCurrent else { return }
        let rect = SelectionGeometry.selectionRect(
            from: start,
            to: end,
            in: bounds,
            magnetRadius: Self.edgeMagnetRadius
        )
        guard rect.width > 3, rect.height > 3 else { return }
        machine.reduce(.confirm)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        onSelect(rect, hitWindow(at: center)?.source ?? fallbackSource, optionKeyHeld)
    }

    /// 按 aspectRatioMode 约束目标点（保持 dragStart 固定，调整 dragCurrent 满足比例）。
    private func constrainToAspectRatio(_ loc: NSPoint) -> NSPoint {
        guard let start = dragStart, let ratio = machine.aspectRatioMode.ratio else { return loc }
        let dx = loc.x - start.x
        let dy = loc.y - start.y
        // 以 X 为基准算 Y（取绝对值再还原方向）
        let absX = abs(dx)
        let absY = absX * CGFloat(ratio.height) / CGFloat(ratio.width)
        return NSPoint(x: loc.x, y: start.y + (dy >= 0 ? absY : -absY))
    }

    private func rectFromPoints(_ a: NSPoint, _ b: NSPoint) -> CGRect {
        CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        )
    }
}
