import AppKit
import CoreGraphics
import Foundation

/// 记录鼠标点击的位置，供录屏画面的「点击效果」使用。
///
/// 为什么自己实现而不是用系统自带的开关：
/// ScreenCaptureKit 的 `showMouseClicks` 会在点击处画一个圈，但实测
/// （macOS 27，真实录制 + 真实点击事件）画面里并没有出现这个圈，
/// 依赖它等于把功能押在一个不确定的行为上。
/// 自己监听点击、自己画，行为可控、也能单独验证。
///
/// 点击效果照飞书（2026-12-19 实测）：点击处一个浅灰的圆，半径从 7 点长到 12 点、约半秒淡出，
/// 画在指针下面。外观的数字在 `RecordingFrameCompositor` 里。
///
/// 坐标：统一用 **CG 全局坐标**（左上角为原点、y 向下），
/// 和 ScreenCaptureKit 的显示器坐标系一致，映射时少一次翻转。
final class MouseClickTracker: @unchecked Sendable {

    struct Mark: Sendable {
        /// CG 全局坐标（左上原点）
        let point: CGPoint
        /// 事件发生时刻（与 CACurrentMediaTime 同一时间基准）
        let timestamp: CFTimeInterval
    }

    private let lock = NSLock()
    private var marks: [Mark] = []
    private var monitor: Any?

    /// 点击效果的存活时长（秒）
    static let highlightDuration: CFTimeInterval = 0.5

    func start() {
        stop()
        let monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let point = Self.globalPoint(of: event) else { return }
            self?.add(point: point)
        }
        lock.lock()
        self.monitor = monitor
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let current = monitor
        monitor = nil
        marks.removeAll()
        lock.unlock()
        if let current {
            NSEvent.removeMonitor(current)
        }
    }

    func add(point: CGPoint) {
        lock.lock()
        marks.append(Mark(point: point, timestamp: CACurrentMediaTime()))
        // 只留最近两秒内的，够用也不会无限增长。
        let cutoff = CACurrentMediaTime() - 2
        marks.removeAll { $0.timestamp < cutoff }
        lock.unlock()
    }

    /// 取最近 `duration` 秒内的点击。
    func recentMarks(within duration: CFTimeInterval = MouseClickTracker.highlightDuration) -> [Mark] {
        let now = CACurrentMediaTime()
        lock.lock()
        defer { lock.unlock() }
        return marks.filter { now - $0.timestamp <= duration }
    }

    /// 把 NSEvent 的位置换算成 CG 全局坐标（左上原点）。
    private static func globalPoint(of event: NSEvent) -> CGPoint? {
        if let cgEvent = event.cgEvent {
            return cgEvent.location
        }
        // 兜底：AppKit 是左下原点，转成 CG 的左上原点。
        let appKit = event.window.map { window in
            window.convertPoint(toScreen: event.locationInWindow)
        } ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(appKit) })
                ?? NSScreen.main else { return nil }
        let cgY = (screen.frame.origin.y + screen.frame.height) - appKit.y
        return CGPoint(x: appKit.x, y: cgY)
    }
}

/// 全局屏幕坐标 → 录像像素坐标的映射。
///
/// 录像覆盖的是某块显示器（或其中一块区域），录像画面是这块区域的像素化结果。
/// 点击事件给的是全局坐标，两者之间要按捕获区域与视频尺寸换算。
struct CaptureFrameMapping: Sendable {
    /// 捕获区域在 CG 全局坐标里的左上角
    let regionOrigin: CGPoint
    /// 捕获区域尺寸（点）
    let regionSize: CGSize
    /// 视频画面尺寸（像素）
    let pixelSize: CGSize

    /// 画面里一个点对应多少个像素（像素数 ÷ 点数）。2 倍屏上原生录就是 2。
    var pixelsPerPoint: CGFloat {
        guard regionSize.width > 0 else { return 1 }
        return pixelSize.width / regionSize.width
    }

    /// 全局坐标 → 像素坐标。落在捕获区域外返回 nil。
    func pixel(for globalPoint: CGPoint) -> CGPoint? {
        guard regionSize.width > 0, regionSize.height > 0 else { return nil }
        let scaleX = pixelSize.width / regionSize.width
        let scaleY = pixelSize.height / regionSize.height
        let x = (globalPoint.x - regionOrigin.x) * scaleX
        let y = (globalPoint.y - regionOrigin.y) * scaleY
        guard x >= 0, y >= 0, x < pixelSize.width, y < pixelSize.height else { return nil }
        return CGPoint(x: x, y: y)
    }
}

/// 录屏时鼠标指针的位置和形状，供合成器把指针自己画上去。
///
/// 飞书的鼠标高亮和点击效果都画在指针**下面**：先画效果，再画指针。
/// 系统采集交出来的画面里，指针已经和画面烙成一张图，没法往它下面插东西。
/// 所以开了鼠标效果时，采集时不要系统的指针，由这里记下指针每一刻在哪里、长什么样，
/// 合成器画完效果再把指针补上去。
///
/// 位置：监听鼠标移动事件，按事件发生的时刻存一小段历史；取位置时按「这一帧显示的时刻」回查。
/// 只在处理那一帧时才去问「指针现在在哪」的话，指针会比画面领先小半帧，快速移动时看得出错位。
/// 鼠标事件的全局监听不需要辅助功能权限。
///
/// 形状：问一次系统约 0.4 毫秒，所以只在可能变了的时候才问（鼠标动过，或有一阵没更新了）。
@MainActor
final class MousePointerTracker {

    /// 一帧画面里的指针
    struct Sample {
        /// 热点（箭头尖端）的 CG 全局坐标（左上原点）
        let location: CGPoint
        /// 热点在指针图像里的位置（点，图像左上为原点）
        let hotSpot: CGPoint
        /// 指针图像的大小（点）
        let imagePoints: CGSize
        /// 指针图像（像素数不少于「点数 × 清晰度」里清晰度刚好够的那张）
        let image: CGImage
    }

    /// 下面几项在任何线程读写，都靠 `lock` 保护
    nonisolated private let lock = NSLock()
    /// 最近一小段历史：鼠标事件的发生时刻和位置，新的在后面
    nonisolated(unsafe) private var samples: [(time: CFTimeInterval, location: CGPoint)] = []
    /// 上一次收到鼠标事件的时刻
    nonisolated(unsafe) private var lastEventTime: CFTimeInterval = 0
    /// 指针的各种清晰度的图像（按清晰度从低到高）
    nonisolated(unsafe) private var images: [(pixelsPerPoint: CGFloat, points: CGSize, image: CGImage)] = []
    /// 热点在图像里的位置（点）
    nonisolated(unsafe) private var hotSpot: CGPoint = .zero
    /// 上一次问系统指针形状的时刻
    nonisolated(unsafe) private var shapeFetchedAt: CFTimeInterval = 0
    nonisolated(unsafe) private var refreshScheduled = false
    private var monitors: [Any] = []

    func start() {
        stop()
        refreshShape()
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        // 指针在别的应用上时走全局监听；在 Rune 自己的窗口上时全局监听收不到，再挂一个本地监听
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.record(event)
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.record(event)
            return event
        }) {
            monitors.append(local)
        }
    }

    func stop() {
        let current = monitors
        monitors.removeAll()
        for monitor in current {
            NSEvent.removeMonitor(monitor)
        }
        lock.lock()
        samples.removeAll()
        lastEventTime = 0
        lock.unlock()
    }

    /// 每帧调一次。觉得指针形状可能变了，就到主线程去重新取一次。
    nonisolated func requestShape() {
        let now = CACurrentMediaTime()
        lock.lock()
        let due = !refreshScheduled && (lastEventTime > shapeFetchedAt || now - shapeFetchedAt > 0.15)
        if due { refreshScheduled = true }
        lock.unlock()
        guard due else { return }
        Task { @MainActor [weak self] in
            self?.refreshShape()
        }
    }

    /// `time` 这一时刻的指针（`time` 和 CACurrentMediaTime 同一时间基准），
    /// 图像按 `pixelsPerPoint` 挑一张清晰度刚好够的。还没取到过指针形状时返回 nil。
    nonisolated func sample(at time: CFTimeInterval, pixelsPerPoint: CGFloat) -> Sample? {
        lock.lock()
        defer { lock.unlock() }
        guard !images.isEmpty else { return nil }

        let location: CGPoint
        if let newest = samples.last, time >= newest.time {
            location = newest.location
        } else if let earlier = samples.last(where: { $0.time <= time }) {
            // 找发生时刻不晚于这一帧的最后一个
            location = earlier.location
        } else if let first = samples.first {
            location = first.location
        } else if let live = CGEvent(source: nil)?.location {
            // 还没收到过鼠标事件（鼠标一直没动过）：问一下现在的位置
            location = live
        } else {
            return nil
        }

        let chosen = images.first { $0.pixelsPerPoint >= pixelsPerPoint } ?? images[images.count - 1]
        return Sample(location: location, hotSpot: hotSpot, imagePoints: chosen.points, image: chosen.image)
    }

    nonisolated private func record(_ event: NSEvent) {
        guard let location = event.cgEvent?.location else { return }
        lock.lock()
        samples.append((event.timestamp, location))
        if samples.count > 64 {
            samples.removeFirst(samples.count - 64)
        }
        lastEventTime = event.timestamp
        lock.unlock()
    }

    /// 问系统要当前的指针：热点在哪、各种清晰度的图像。必须在主线程。
    private func refreshShape() {
        let now = CACurrentMediaTime()
        lock.lock()
        shapeFetchedAt = now
        refreshScheduled = false
        lock.unlock()

        guard let cursor = NSCursor.currentSystem else { return }
        let image = cursor.image
        let points = image.size
        var fresh: [(pixelsPerPoint: CGFloat, points: CGSize, image: CGImage)] = []
        if points.width > 0 {
            for representation in image.representations {
                guard let bitmap = representation as? NSBitmapImageRep, let cgImage = bitmap.cgImage else { continue }
                fresh.append((CGFloat(bitmap.pixelsWide) / points.width, points, cgImage))
            }
        }
        // 取不到图像（系统没给）就沿用上一次的
        guard !fresh.isEmpty else { return }
        fresh.sort { $0.pixelsPerPoint < $1.pixelsPerPoint }
        lock.lock()
        images = fresh
        hotSpot = cursor.hotSpot
        lock.unlock()
    }
}
