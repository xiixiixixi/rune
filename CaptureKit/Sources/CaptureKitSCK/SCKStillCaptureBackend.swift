import AppKit
import CaptureKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// 基于 ScreenCaptureKit 的静态截图引擎（单帧，非持续推流）。
///
/// 设计依据：M1 设计文档 §3.1 —— 优先走 `SCScreenshotManager`（macOS 14+ 单帧 API），
/// 比录屏用的 `SCStream`（持续推流）轻得多。
///
/// 类型设计说明：
/// - `CaptureEngine` 协议要求 `Sendable`，本类型因此用 `final class` + `@unchecked Sendable`。
///   当前实现无可变状态（预热缓存见下），因此线程安全。
/// - 预热缓存：本轮（M1 第⑤步最小切片）暂不缓存 `SCShareableContent`，每次截图现取。
///   原因是 `SCShareableContent` 不符合 `Sendable`，缓存它需引入 actor 或加锁；
///   Swift 6 禁止在 async 上下文用 `NSLock`，而性能优化的预热逻辑属于下一轮范围，
///   本轮先把功能通路跑通。`prewarm()` 走协议默认空实现。
/// - 本 target 单独存在，是为了让纯逻辑的 `CaptureKit` target 可在无屏幕权限/无 SCK
///   的环境下用 `swift test` 独立验证。
public final class SCKStillCaptureBackend: StillCaptureBackend, @unchecked Sendable {
    /// 排除的应用 bundleID 集合（默认排除本应用自身，避免把悬浮 UI 录进去）。
    private let excludingBundleIDs: Set<String>

    /// 屏幕清单缓存：SCShareableContent 查询要 0.5–1.5s（截图卡顿的元凶），
    /// 用 actor 存 5 秒内的快照；prewarm 提前填好，capture 直接命中。
    /// 单例共享：编排器的常驻保温（25s 循环）焐热的是同一份缓存，
    /// 选区界面等其它实例才能零等待命中，而不是各查各的。
    private let store = ContentStore.shared

    public init(excludingBundleIDs: Set<String> = []) {
        var ids = excludingBundleIDs
        if let myBundleID = Bundle.main.bundleIdentifier {
            ids.insert(myBundleID)
        }
        self.excludingBundleIDs = ids
    }

    // MARK: - CaptureEngine

    /// 取屏幕清单（共享保温缓存，命中即返）。prewarm/常驻保温已把快照焐热，
    /// 调用方（选区界面等）不必再付 0.5–1.5s 的现查成本。
    public func shareableContent() async throws -> ShareableContentSnapshot {
        ShareableContentSnapshot(content: try await store.fetch().content)
    }

    /// 保温缓存里此刻有没有可直接用的屏幕清单（不触发现查）。
    /// 选区浮层靠它决定"先定格再露面"（清单是热的、定格只要一次抓帧）
    /// 还是退回"浮层先出场"（清单是冷的、现查要半秒以上，不能让界面干等）。
    public func hasWarmShareableContent() async -> Bool {
        await store.isWarm()
    }

    /// 强制现查一次屏幕清单并更新保温缓存。
    /// 缓存最多 30 秒旧：这期间新开出来的窗口还不在里面，
    /// 定格帧要排除它们时必须先刷新，否则会把 Rune 自己的窗口烤进画面。
    public func refreshShareableContent() async throws -> ShareableContentSnapshot {
        ShareableContentSnapshot(content: try await store.fetch(force: true).content)
    }

    /// 预热：填屏幕清单缓存 + 用 1×1 像素不可见小图焐热采集管线。
    /// 在选区 overlay 弹出时调用，拖框期间就完成，松手即拍。
    public func prewarm() async throws {
        let content = try await store.fetch(force: true).content
        guard let display = content.displays.first else { return }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: content.applications.filter {
                excludingBundleIDs.contains($0.bundleIdentifier)
            },
            exceptingWindows: []
        )
        let config = SCStreamConfiguration()
        config.width = 1
        config.height = 1
        config.showsCursor = false
        _ = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    public func capture(_ target: CaptureTarget) async throws -> CapturedFrame {
        let content = try await contentFor(target)

        // 跨显示器选区：分别截取每块屏幕上的交集，再按全局位置拼成一张图。
        // 单块显示器路径仍走下面的轻量单帧逻辑。
        if case .region(let globalRect) = target {
            let intersecting = content.displays.filter { !$0.frame.intersection(globalRect).isNull }
            if intersecting.count > 1 {
                return try await captureCrossDisplayRegion(globalRect, displays: intersecting, content: content)
            }
        }

        let (filter, displayID, coveredPointsWidth) = try buildFilter(for: target, in: content)
        let config = SCStreamConfiguration()
        configure(config: config, filter: filter, target: target, content: content)

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            throw CaptureError.captureFailed
        }

        let scaleFactor: CGFloat
        if coveredPointsWidth > 0 {
            // 缩放倍率 = 实际像素宽 ÷ 这一帧覆盖的**点**宽。
            // 区域截图时覆盖的是选区（点），不是整块显示器——早前这里错用
            // filter.contentRect（显示器宽）去除，得到的是「选区宽 ÷ 屏宽」，
            // 滚动截图拿它换算滚轮步长时会把步长缩到实际值的几分之一，
            // 于是正常滚动被判成「超出指令位移范围」而被拒。
            scaleFactor = CGFloat(image.width) / coveredPointsWidth
        } else {
            scaleFactor = await Self.mainScreenScaleFactor()
        }
        return CapturedFrame(
            image: image,
            scaleFactor: scaleFactor,
            displayID: displayID
        )
    }

    private func captureCrossDisplayRegion(
        _ globalRect: CGRect,
        displays: [SCDisplay],
        content: SCShareableContent
    ) async throws -> CapturedFrame {
        let excludedApps = content.applications.filter {
            excludingBundleIDs.contains($0.bundleIdentifier)
        }
        var pieces: [(rect: CGRect, image: CGImage, scale: CGFloat)] = []

        for display in displays {
            let intersection = globalRect.intersection(display.frame)
            guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { continue }
            let filter = SCContentFilter(
                display: display,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            let scale = CGFloat(filter.pointPixelScale)
            let config = SCStreamConfiguration()
            config.sourceRect = CGRect(
                x: intersection.minX - display.frame.minX,
                y: intersection.minY - display.frame.minY,
                width: intersection.width,
                height: intersection.height
            )
            config.width = Int(intersection.width * scale)
            config.height = Int(intersection.height * scale)
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA

            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            pieces.append((intersection, image, scale))
        }

        guard !pieces.isEmpty else { throw CaptureError.captureFailed }
        let outputScale = pieces.map(\.scale).max() ?? 1
        let width = max(1, Int(globalRect.width * outputScale))
        let height = max(1, Int(globalRect.height * outputScale))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        ) else { throw CaptureError.captureFailed }

        context.interpolationQuality = .high
        // 注意：不翻转 CTM。实测（红蓝探针）裸 CGContext 里 draw(image) 本来
        // 就是正立的；此前先 scaleBy(y:-1) 再画，会把拼接结果上下颠倒。
        for piece in pieces {
            // piece.rect 是 CG 坐标（y 向下），换算到画布的 y 向上坐标：
            // 只翻"位置"，不翻画面方向
            let dest = CGRect(
                x: (piece.rect.minX - globalRect.minX) * outputScale,
                y: CGFloat(height) - (piece.rect.maxY - globalRect.minY) * outputScale,
                width: piece.rect.width * outputScale,
                height: piece.rect.height * outputScale
            )
            context.draw(piece.image, in: dest)
        }
        guard let image = context.makeImage() else { throw CaptureError.captureFailed }
        return CapturedFrame(image: image, scaleFactor: outputScale, displayID: nil)
    }

    // MARK: - 私有：内容获取 / 过滤器 / 配置

    /// 取屏幕清单：命中缓存直接用；窗口目标在缓存里找不到对应窗口时
    /// （窗口刚打开等），强制刷新一次再试。
    private func contentFor(_ target: CaptureTarget) async throws -> SCShareableContent {
        let cached = try await store.fetch().content
        if case .window(let windowID) = target,
           !cached.windows.contains(where: { $0.windowID == windowID }) {
            return try await store.fetch(force: true).content
        }
        return cached
    }

    private func fetchShareableContent() async throws -> SCShareableContent {
        try await store.fetch().content
    }

    /// - Returns: (过滤器, 显示器 ID, 本帧覆盖的**点**宽度)。
    ///   第三项用于算缩放倍率：必须是这一帧真正拍到的点宽（区域截图是选区
    ///   宽，显示器/窗口截图才是 filter.contentRect 的宽）。
    private func buildFilter(
        for target: CaptureTarget,
        in content: SCShareableContent
    ) throws -> (filter: SCContentFilter, displayID: CGDirectDisplayID?, coveredPointsWidth: CGFloat) {
        let excludedApps = content.applications.filter {
            excludingBundleIDs.contains($0.bundleIdentifier)
        }

        switch target {
        case .fullscreen:
            guard let display = content.displays.first else {
                throw CaptureError.captureFailed
            }
            let filter = SCContentFilter(
                display: display,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            return (filter, display.displayID, filter.contentRect.width)

        case .display(let displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureError.captureFailed
            }
            let filter = SCContentFilter(
                display: display,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            return (filter, displayID, filter.contentRect.width)

        case .region(let globalRect):
            // 选区是全局 CG 点坐标（主屏左上原点）。用选区中心点判断所属
            // 显示器（修正 ScreenRecordingManager 写死主屏的 bug）。
            let center = CGPoint(x: globalRect.midX, y: globalRect.midY)
            guard let display = displayContaining(point: center, in: content.displays) else {
                throw CaptureError.captureFailed
            }
            let filter = SCContentFilter(
                display: display,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            // 选区限制在该 display 内（clamp 防越界）——与 configure() 用的是
            // 同一个矩形，保证这里量到的点宽就是实际拍到的宽度。
            let clamped = globalRect.intersection(display.frame)
            return (filter, display.displayID, clamped.width)

        case .window(let windowID):
            // 从可共享内容的窗口列表里按 windowID 匹配到 SCWindow。
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                throw CaptureError.captureFailed
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            return (filter, nil, filter.contentRect.width)
        }
    }

    /// 返回包含某点的显示器。display.frame 是全局点坐标（AppKit 左下原点）。
    private func displayContaining(
        point: CGPoint,
        in displays: [SCDisplay]
    ) -> SCDisplay? {
        displays.first { $0.frame.contains(point) }
    }

    /// 配置 SCStreamConfiguration。
    /// - 全屏/显示器/窗口：输出尺寸 = contentRect × scale，不设 sourceRect。
    /// - 区域：输出尺寸 = sourceRect × scale，并设 sourceRect 裁剪到选区。
    private func configure(
        config: SCStreamConfiguration,
        filter: SCContentFilter,
        target: CaptureTarget,
        content: SCShareableContent
    ) {
        let scale = CGFloat(filter.pointPixelScale)

        switch target {
        case .region(let globalRect):
            // sourceRect 在"所选 display 的逻辑坐标系"内（原点对该 display 的 contentRect）。
            // X/Y 都要减去 display origin（修正 ScreenRecordingManager 漏 Y 轴换算的 bug）。
            guard let display = displayContaining(
                point: CGPoint(x: globalRect.midX, y: globalRect.midY),
                in: content.displays
            ) else {
                // 找不到显示器时回退到全 contentRect（不应发生，buildFilter 已抛错）
                config.width = Int(filter.contentRect.width * scale)
                config.height = Int(filter.contentRect.height * scale)
                break
            }
            // 选区限制在该 display 内（clamp 防越界）
            let clamped = globalRect.intersection(display.frame)
            // 换算到 display 局部坐标（display.frame.origin 为该屏在全局的原点）
            let localRect = CGRect(
                x: clamped.origin.x - display.frame.origin.x,
                y: clamped.origin.y - display.frame.origin.y,
                width: clamped.width,
                height: clamped.height
            )
            config.sourceRect = localRect
            config.width = Int(clamped.width * scale)
            config.height = Int(clamped.height * scale)

        default:
            // 全屏 / 显示器 / 窗口：用 contentRect 整体
            config.width = Int(filter.contentRect.width * scale)
            config.height = Int(filter.contentRect.height * scale)
        }

        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
    }

    @MainActor
    private static func mainScreenScaleFactor() -> CGFloat {
        NSScreen.main?.backingScaleFactor ?? 2.0
    }
}

// MARK: - 屏幕清单缓存

/// SCShareableContent 不符合 Sendable，跨隔离区传递需要 Sendable 包装。
public struct ShareableContentSnapshot: @unchecked Sendable {
    public let content: SCShareableContent
}

/// SCShareableContent 不符合 Sendable，用 @unchecked Sendable 包一层存进 actor。
/// 它本身是不可变快照，跨隔离区只读是安全的。
private actor ContentStore {
    /// 全进程共享：编排器常驻保温、选区界面、各截图后端命中同一份缓存。
    static let shared = ContentStore()

    struct Snapshot: @unchecked Sendable {
        let content: SCShareableContent
    }

    private var snapshot: Snapshot?
    private var fetchedAt: Date = .distantPast
    /// 屏幕布局很少变；30 秒内直接复用快照（覆盖慢慢拖框的场景），过期自动重查
    private let ttl: TimeInterval = 30

    /// 返回值必须是 Sendable 包装（Swift 6 禁止 actor 直接返回非 Sendable），
    /// 调用方自行 .content 拆箱。
    func fetch(force: Bool = false) async throws -> Snapshot {
        if !force, let snapshot, Date().timeIntervalSince(fetchedAt) < ttl {
            return snapshot
        }
        let fresh = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        let newSnapshot = Snapshot(content: fresh)
        self.snapshot = newSnapshot
        self.fetchedAt = Date()
        return newSnapshot
    }

    /// 缓存里有没有未过期的快照（只看不查）。
    func isWarm() -> Bool {
        snapshot != nil && Date().timeIntervalSince(fetchedAt) < ttl
    }
}
