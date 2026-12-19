#if DEBUG
import AppKit
import AVFoundation
import CoreText
import Foundation

/// 编码器基准（DEBUG 审计通道）。
///
/// 用一段**合成画面**走真实的写入器，量出成片的参数与画质。
/// 不读屏幕、不发鼠标键盘事件：画面全部由代码生成（静态界面 + 滚动的文档面板 +
/// 移动的照片卡片 + 光标），同一台机器上每次跑的输入逐像素一样，
/// 所以「改之前」和「改之后」的数字可以直接比。
///
/// 命令行参数：
/// - `--audit-encode=video`            合成画面 → `RecordingSession` → MP4
/// - `--audit-encode=gif`              现成 MP4 → `GIFExporter` → GIF
/// - `--audit-encode-out=路径`         报告输出路径
/// - `--audit-encode-mp4=路径`         MP4 输出路径
/// - `--audit-encode-gif=路径`         GIF 输出路径
/// - `--audit-encode-src=路径`         GIF 的源视频
/// - `--audit-encode-size=宽x高`       合成画面尺寸（默认 1920x1080）
/// - `--audit-encode-seconds=秒`       时长（默认 8）
/// - `--audit-encode-fps=帧率`         帧率（默认 30）
/// - `--audit-encode-gif-pixels=像素数` GIF 成片面积上限（默认用 `GIFExporter.Defaults`）
/// - `--audit-encode-gif-fps=帧率`     GIF 抽帧帧率（默认用 `GIFExporter.Defaults`）
/// - `--audit-encode-gif-only=1`      现成的 GIF 只量不导出（给别的引擎出的文件打分用）
enum EncodingBenchmarkAudit {
    static func run() async {
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ key: String) -> String? {
            guard let argument = arguments.first(where: { $0.hasPrefix("--\(key)=") }) else { return nil }
            return String(argument.dropFirst("--\(key)=".count))
        }
        var parsed = Config()
        parsed.mode = value("audit-encode") ?? "video"
        parsed.report = value("audit-encode-out") ?? "/tmp/rune-encode-audit.txt"
        parsed.mp4 = value("audit-encode-mp4") ?? "/tmp/rune-encode-audit.mp4"
        parsed.gif = value("audit-encode-gif") ?? "/tmp/rune-encode-audit.gif"
        parsed.src = value("audit-encode-src") ?? parsed.mp4
        parsed.seconds = Double(value("audit-encode-seconds") ?? "8") ?? 8
        parsed.fps = Int(value("audit-encode-fps") ?? "30") ?? 30
        if let raw = value("audit-encode-gif-pixels"), let value = Int(raw) {
            parsed.gifMaximumPixels = value
        }
        if let raw = value("audit-encode-gif-fps"), let value = Int(raw) {
            parsed.gifFrameRate = value
        }
        parsed.gifOnly = value("audit-encode-gif-only") == "1"
        if let raw = value("audit-encode-size") {
            let parts = raw.lowercased().split(separator: "x").compactMap { Int($0) }
            if parts.count == 2 {
                parsed.width = parts[0]
                parsed.height = parts[1]
            }
        }

        // 定型成不可变的再交给并行任务：任务里读到的和这里写的是同一份
        let config = parsed
        let started = Date()
        let report: [String] = await Task.detached(priority: .userInitiated) {
            var lines: [String]
            if config.mode == "gif" {
                lines = await gifBenchmark(config)
            } else {
                lines = await videoBenchmark(config)
            }
            lines.append("耗时: \(String(format: "%.1f", Date().timeIntervalSince(started))) 秒")
            return lines
        }.value

        try? report.joined(separator: "\n").write(toFile: config.report, atomically: true, encoding: .utf8)
        await MainActor.run { NSApp.terminate(nil) }
    }

    struct Config: Sendable {
        var mode = "video"
        var report = "/tmp/rune-encode-audit.txt"
        var mp4 = "/tmp/rune-encode-audit.mp4"
        var gif = "/tmp/rune-encode-audit.gif"
        var src = "/tmp/rune-encode-audit.mp4"
        var width = 1920
        var height = 1080
        var seconds = 8.0
        var fps = 30
        var gifMaximumPixels = GIFExporter.Defaults.maximumPixels
        var gifFrameRate = GIFExporter.Defaults.frameRate
        var gifOnly = false
    }

    // MARK: - 视频：合成画面 → MP4

    static func videoBenchmark(_ config: Config) async -> [String] {
        let url = URL(fileURLWithPath: config.mp4)
        try? FileManager.default.removeItem(at: url)

        guard let clip = SyntheticClip(width: config.width, height: config.height, fps: config.fps) else {
            return ["FAIL: 合成画面建不出来"]
        }
        let frameCount = max(1, Int(config.seconds * Double(config.fps)))

        let session: RecordingSession
        do {
            session = try RecordingSession(
                outputURL: url,
                width: config.width,
                height: config.height,
                fps: config.fps,
                includeSystemAudio: false,
                includeMicrophone: false
            )
        } catch {
            return ["FAIL: 写入器建不出来 \(error.localizedDescription)"]
        }
        guard await session.startWriting() else {
            return ["FAIL: 写入器没启动 \(session.writerStatus) \(session.writerError ?? "")"]
        }

        // 按帧率真实节拍喂帧：和屏幕采集来帧的节奏一致，写入器该有的压力都会有。
        session.isCapturing = true
        let start = CACurrentMediaTime()
        var fed = 0
        for index in 0..<frameCount {
            let due = start + Double(index) / Double(config.fps)
            let now = CACurrentMediaTime()
            if due > now {
                try? await Task.sleep(nanoseconds: UInt64((due - now) * 1_000_000_000))
            }
            guard let sample = clip.makeSample(index: index) else { continue }
            session.appendVideoSample(sample)
            fed += 1
        }
        session.isCapturing = false
        session.finishInputs()
        await session.finishWriting()

        guard session.didFinishSuccessfully else {
            return ["FAIL: 写入器没收好尾 \(session.writerStatus) \(session.writerError ?? "")"]
        }
        var lines = await MediaReport.video(url: url, fedFrames: fed, expectedFrames: frameCount, fps: config.fps, clip: clip)
        lines.append(contentsOf: outputRuleLines(width: clip.width, height: clip.height, fps: config.fps))
        return lines
    }

    /// 成片规则自检：把「写死的规则」在几组尺寸上算一遍，和事先写好的标准答案对照。
    /// 规则被人改错时，这里会直接打出 FAIL。
    static func outputRuleLines(width: Int, height: Int, fps: Int) -> [String] {
        var lines: [String] = []
        let bitRate = RecordingOutputRules.bitRate(width: width, height: height, fps: fps)
        lines.append("=== 成片规则自检 ===")
        lines.append("码率规则: \(fps) × \(width) × \(height) ÷ 5 = \(bitRate) 比特/秒（\(String(format: "%.2f", Double(bitRate) / 1_000_000)) 兆比特/秒）")
        lines.append("峰值规则: 飞书写的是不超过平均的 1.2 倍；苹果的写入器对 H.264 不支持设这个上限（设了直接报错），实际峰值见上面的「每秒数据量」")
        lines.append("关键帧规则: 每 \(RecordingOutputRules.keyFrameInterval(fps: fps)) 帧一个（\(fps) 帧/秒时正好 3 秒）")
        // ((选区宽、高（点）, 屏幕倍率), 应得出的成片像素尺寸)
        let cases: [((Double, Double, Double), (Int, Int))] = [
            ((1920, 1080, 2), (3840, 2160)),
            // 飞书实测样片：2 倍屏满屏选区（内缩 2 点）→ 成片 3832x2152，没有缩
            ((1916, 1076, 2), (3832, 2152)),
            ((1140, 600, 2), (2280, 1200)),
            // 超过 1920x1080 点：先缩到 1920x1080 点以内，再乘倍率
            ((2560, 1440, 2), (3840, 2160)),
            ((2560, 1440, 1), (1920, 1080)),
            ((1920, 1080, 1), (1920, 1080)),
            ((2000, 1000, 2), (3840, 1920)),
            ((1080, 1920, 2), (1214, 2160)),
            ((563.5, 400.25, 2), (1126, 800)),
            ((801, 601, 1), (800, 600)),
        ]
        var failed = 0
        var parts: [String] = []
        for (source, expected) in cases {
            let fitted = RecordingOutputRules.outputSize(widthPoints: source.0, heightPoints: source.1, scale: source.2)
            let ok = fitted.width == expected.0 && fitted.height == expected.1
            if !ok { failed += 1 }
            let shown = "\(source.0)x\(source.1)点(\(source.2)倍屏)→\(fitted.width)x\(fitted.height)像素"
            parts.append(shown + (ok ? "" : "（应为 \(expected.0)x\(expected.1)）"))
        }
        lines.append("尺寸规则（选区按点封顶 1920x1080，像素数 = 点数 × 屏幕倍率）: " + parts.joined(separator: "，"))
        lines.append(failed == 0 ? "规则自检: 全部通过" : "FAIL: 有 \(failed) 条尺寸规则的结果和标准答案不一样")
        return lines
    }

    // MARK: - GIF：MP4 → GIF

    static func gifBenchmark(_ config: Config) async -> [String] {
        let source = URL(fileURLWithPath: config.src)
        guard FileManager.default.fileExists(atPath: source.path) else {
            return ["FAIL: 源视频不存在 \(source.path)"]
        }
        let output = URL(fileURLWithPath: config.gif)
        if config.gifOnly {
            guard FileManager.default.fileExists(atPath: output.path) else {
                return ["FAIL: 现成的 GIF 不存在 \(output.path)"]
            }
            return await MediaReport.gif(url: output, source: source, elapsed: 0, frameRate: config.gifFrameRate)
        }
        try? FileManager.default.removeItem(at: output)

        let started = Date()
        guard let result = await GIFExporter.export(
            asset: AVURLAsset(url: source),
            to: output,
            maximumPixels: config.gifMaximumPixels,
            frameRate: config.gifFrameRate
        ) else {
            return ["FAIL: GIF 导出失败"]
        }
        return await MediaReport.gif(
            url: result,
            source: source,
            elapsed: Date().timeIntervalSince(started),
            frameRate: config.gifFrameRate
        )
    }
}

// MARK: - 合成画面

/// 合成测试画面：静态界面 + 滚动的文档面板 + 移动的照片卡片 + 光标。
///
/// 每一帧只由「第几帧」决定：重跑逐像素一致，改前改后的数字才能直接比。
/// 静态界面压不出码率差别，所以专门放了会动的高频内容——
/// 照片卡片带颗粒纹理、文档面板每秒上移 240 像素。
final class SyntheticClip {
    let width: Int
    let height: Int
    let fps: Int

    private let unit: CGFloat
    private let background: CGImage
    private let document: CGImage
    private let documentHeight: CGFloat
    private let card: CGImage
    private let cardSize: CGSize
    /// 滚动面板在画面里的位置（左上原点）
    private let panel: CGRect
    private var pool: CVPixelBufferPool?

    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue

    private static let sidebarItems = ["收件箱", "今天", "本周", "稍后处理", "已归档", "草稿箱"]
    private static let paragraphs = [
        "一、长截图：拼接引擎已经换成新做法，周期版式的页面也不再拼错。",
        "二、录屏：编码参数对齐完成，同样一段画面文件小了一半以上。",
        "三、下周计划：标注工具、取字与翻译，预计各需要两到三天。",
        "风险：Retina 屏上的实测还缺一轮，等外接屏到位后补上。",
        "备注：以上数据都来自同一台机器的重复运行，可以随时复跑核对。",
    ]
    private static let documentSentences = [
        "本周完成了截图引擎的对齐工作，长截图与录屏都已换成新做法。",
        "The quick brown fox jumps over the lazy dog. 0123456789",
        "录屏文件比之前小了一半多，画质没有肉眼可见的差别。",
        "Pack my box with five dozen liquor jugs. The five boxing wizards jump quickly.",
        "How vexingly quick daft zebras jump! Sphinx of black quartz, judge my vow.",
        "下一步是标注工具与取字，预计各需要两到三天。",
    ]

    init?(width: Int, height: Int, fps: Int) {
        self.width = width
        self.height = height
        self.fps = max(1, fps)
        unit = CGFloat(height) / 1080
        let viewWidth = CGFloat(width)
        let viewHeight = CGFloat(height)
        let panelWidth = (viewWidth * 0.28).rounded()
        let panelHeight = (viewHeight * 0.60).rounded()
        panel = CGRect(
            x: (viewWidth * 0.585).rounded(),
            y: (viewHeight * 0.205).rounded(),
            width: panelWidth,
            height: panelHeight
        )
        documentHeight = (viewHeight * 4.4).rounded()
        cardSize = CGSize(width: (380 * unit).rounded(), height: (250 * unit).rounded())
        guard let background = Self.renderBackground(
            viewSize: CGSize(width: viewWidth, height: viewHeight),
            panel: panel,
            unit: unit
        ), let document = Self.renderDocument(
            width: Int(panelWidth),
            height: Int(documentHeight),
            unit: unit
        ), let card = Self.renderCard(size: cardSize) else {
            return nil
        }
        self.background = background
        self.document = document
        self.card = card
    }

    /// 第 `index` 帧，包成和屏幕采集一样的采样（带时间戳）。
    func makeSample(index: Int) -> CMSampleBuffer? {
        guard let buffer = makePixelBuffer(index: index) else { return nil }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescriptionOut: &description
        ) == noErr, let description else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            presentationTimeStamp: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps)),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: description,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    /// 第 `index` 帧的像素（BGRA，行 0 是画面最上面一行）。
    func makePixelBuffer(index: Int) -> CVPixelBuffer? {
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &created)
            pool = created
        }
        var buffer: CVPixelBuffer?
        guard let pool,
              CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: Self.colorSpace,
                bitmapInfo: Self.bitmapInfo
              ) else { return nil }
        draw(index: index, in: context)
        return buffer
    }

    private func draw(index: Int, in context: CGContext) {
        let time = Double(index) / Double(fps)
        let viewWidth = CGFloat(width)
        let viewHeight = CGFloat(height)

        context.interpolationQuality = .default
        context.draw(background, in: CGRect(x: 0, y: 0, width: viewWidth, height: viewHeight))

        // 滚动的文档面板：内容随时间上移
        context.saveGState()
        context.clip(to: CGRect(
            x: panel.minX,
            y: viewHeight - panel.maxY,
            width: panel.width,
            height: panel.height
        ))
        let offset = CGFloat(time * 240) * unit
        context.draw(document, in: CGRect(
            x: panel.minX,
            y: viewHeight - panel.minY + offset - documentHeight,
            width: panel.width,
            height: documentHeight
        ))
        context.restoreGState()

        // 照片卡片：沿李萨如轨迹移动，始终落在亚像素位置上
        let cardX = viewWidth * 0.46 + viewWidth * 0.15 * CGFloat(sin(time * 2 * Double.pi * 0.35))
        let cardY = viewHeight * 0.60 + viewHeight * 0.11 * CGFloat(sin(time * 2 * Double.pi * 0.5 + 1.0))
        context.interpolationQuality = .high
        context.draw(card, in: CGRect(
            x: cardX - cardSize.width / 2,
            y: viewHeight - cardY - cardSize.height / 2,
            width: cardSize.width,
            height: cardSize.height
        ))

        // 光标
        let pointer = CGPoint(
            x: viewWidth * 0.10 + viewWidth * 0.075 * CGFloat(time),
            y: viewHeight * 0.30 + viewHeight * 0.22 * CGFloat(sin(time * 0.9))
        )
        drawCursor(at: pointer, in: context)
    }

    private func drawCursor(at point: CGPoint, in context: CGContext) {
        let outline: [(CGFloat, CGFloat)] = [
            (0, 0), (0, 16.5), (4.2, 12.6), (7.0, 19.0), (9.4, 18.0), (6.6, 11.8), (12.6, 11.8),
        ]
        let path = CGMutablePath()
        for (position, corner) in outline.enumerated() {
            let vertex = CGPoint(
                x: point.x + corner.0 * unit,
                y: CGFloat(height) - (point.y + corner.1 * unit)
            )
            if position == 0 { path.move(to: vertex) } else { path.addLine(to: vertex) }
        }
        path.closeSubpath()
        context.setShadow(offset: CGSize(width: 0, height: -1), blur: 2, color: CGColor(gray: 0, alpha: 0.35))
        context.addPath(path)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.addPath(path)
        context.setStrokeColor(CGColor(gray: 0.1, alpha: 1))
        context.setLineWidth(max(1, 1.2 * unit))
        context.strokePath()
    }

    // MARK: 静态底图

    private static func renderBackground(viewSize: CGSize, panel: CGRect, unit: CGFloat) -> CGImage? {
        guard let context = makeContext(width: Int(viewSize.width), height: Int(viewSize.height)) else { return nil }
        let viewWidth = viewSize.width
        let viewHeight = viewSize.height

        // 壁纸
        fillLinearGradient(
            context,
            in: CGRect(x: 0, y: 0, width: viewWidth, height: viewHeight),
            top: (0.86, 0.89, 0.94),
            bottom: (0.72, 0.77, 0.86)
        )

        // 主窗口（位图上下文的坐标原点在左下，窗口底边贴着画面下方算）
        let insetX = (viewWidth * 0.07).rounded()
        let insetY = (viewHeight * 0.07).rounded()
        let window = CGRect(
            x: insetX,
            y: insetY,
            width: viewWidth - insetX * 2,
            height: viewHeight - insetY * 2
        )
        let corner = 12 * unit
        context.setShadow(offset: CGSize(width: 0, height: -10 * unit), blur: 30 * unit, color: CGColor(gray: 0, alpha: 0.22))
        context.addPath(CGPath(roundedRect: window, cornerWidth: corner, cornerHeight: corner, transform: nil))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)

        context.saveGState()
        context.addPath(CGPath(roundedRect: window, cornerWidth: corner, cornerHeight: corner, transform: nil))
        context.clip()

        // 标题栏 + 红绿灯
        let titleHeight = (44 * unit).rounded()
        context.setFillColor(red: 0.965, green: 0.965, blue: 0.975, alpha: 1)
        context.fill(CGRect(x: window.minX, y: window.maxY - titleHeight, width: window.width, height: titleHeight))
        let lightCenterY = window.maxY - titleHeight / 2
        let lights: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (22, 1.0, 0.37, 0.34), (42, 1.0, 0.74, 0.18), (62, 0.15, 0.79, 0.25),
        ]
        for light in lights {
            context.setFillColor(red: light.1, green: light.2, blue: light.3, alpha: 1)
            context.fillEllipse(in: CGRect(
                x: window.minX + light.0 * unit - 6.5 * unit,
                y: lightCenterY - 6.5 * unit,
                width: 13 * unit,
                height: 13 * unit
            ))
        }
        drawText("Rune · 周报整理", in: context, x: window.midX - 46 * unit, y: lightCenterY - 7 * unit, size: 14 * unit)

        // 侧栏
        let sideWidth = (window.width * 0.21).rounded()
        context.setFillColor(red: 0.95, green: 0.955, blue: 0.97, alpha: 1)
        context.fill(CGRect(
            x: window.minX,
            y: window.minY,
            width: sideWidth,
            height: window.height - titleHeight
        ))
        var itemY = window.maxY - titleHeight - 34 * unit
        for item in sidebarItems {
            drawText(item, in: context, x: window.minX + 24 * unit, y: itemY, size: 14 * unit, color: CGColor(gray: 0.3, alpha: 1))
            itemY -= 32 * unit
        }

        // 正文：标题 + 段落
        let textX = window.minX + sideWidth + 32 * unit
        let textMaxX = panel.minX - 24 * unit
        drawText("产品周报 · 12 月第 3 周", in: context, x: textX, y: window.maxY - titleHeight - 46 * unit, size: 22 * unit, bold: true)
        var paragraphY = window.maxY - titleHeight - 86 * unit
        for paragraph in paragraphs {
            for line in wrap(paragraph, size: 14 * unit, maxWidth: textMaxX - textX) {
                drawText(line, in: context, x: textX, y: paragraphY, size: 14 * unit, color: CGColor(gray: 0.22, alpha: 1))
                paragraphY -= 24 * unit
            }
            paragraphY -= 10 * unit
        }
        context.restoreGState()

        // 滚动面板的底和外框（面板里的内容每帧另画）
        let panelFrame = CGRect(
            x: panel.minX,
            y: viewHeight - panel.maxY,
            width: panel.width,
            height: panel.height
        )
        context.addPath(CGPath(roundedRect: panelFrame, cornerWidth: 10 * unit, cornerHeight: 10 * unit, transform: nil))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillPath()
        context.addPath(CGPath(roundedRect: panelFrame, cornerWidth: 10 * unit, cornerHeight: 10 * unit, transform: nil))
        context.setStrokeColor(red: 0.82, green: 0.84, blue: 0.88, alpha: 1)
        context.setLineWidth(max(1, unit))
        context.strokePath()

        return context.makeImage()
    }

    /// 文档面板的内容：一张很高的长图，滚动时从中截取一段。
    private static func renderDocument(width: Int, height: Int, unit: CGFloat) -> CGImage? {
        guard let context = makeContext(width: width, height: height) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))

        let margin = 16 * unit
        let lineHeight = 28 * unit
        var cursorY = CGFloat(height) - 30 * unit
        var index = 0
        var section = 1
        while cursorY > 0 {
            if index % 9 == 0 {
                drawText("第 \(section) 节 · 进展与计划", in: context, x: margin, y: cursorY, size: 16 * unit, bold: true, color: CGColor(red: 0.16, green: 0.33, blue: 0.76, alpha: 1))
                cursorY -= lineHeight + 4 * unit
                section += 1
            } else {
                let sentence = documentSentences[index % documentSentences.count]
                drawText(sentence, in: context, x: margin, y: cursorY, size: 15 * unit, color: CGColor(gray: 0.18, alpha: 1))
                cursorY -= lineHeight
            }
            index += 1
        }
        return context.makeImage()
    }

    /// 照片卡片：渐变色 + 颗粒纹理。静态界面压不出码率差别，颗粒才压得出。
    private static func renderCard(size: CGSize) -> CGImage? {
        let width = Int(size.width)
        let height = Int(size.height)
        guard width > 0, height > 0, let context = makeContext(width: width, height: height) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        fillLinearGradient(context, in: rect, top: (0.18, 0.52, 0.87), bottom: (0.75, 0.33, 0.79))
        context.setFillColor(CGColor(red: 1, green: 0.85, blue: 0.4, alpha: 0.55))
        context.fillEllipse(in: CGRect(x: rect.width * 0.12, y: rect.height * 0.52, width: rect.width * 0.34, height: rect.width * 0.34))
        context.setFillColor(CGColor(red: 0.2, green: 0.95, blue: 0.8, alpha: 0.45))
        context.fillEllipse(in: CGRect(x: rect.width * 0.55, y: rect.height * 0.10, width: rect.width * 0.40, height: rect.width * 0.40))

        guard let data = context.data else { return nil }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = width * 4
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for y in 0..<height {
            for x in 0..<width {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                let grain = Int(state & 0x1F) - 15
                let base = y * bytesPerRow + x * 4
                for channel in 0..<3 {
                    pixels[base + channel] = UInt8(min(255, max(0, Int(pixels[base + channel]) + grain)))
                }
            }
        }
        return context.makeImage()
    }

    // MARK: 画图小工具

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    }

    private static func fillLinearGradient(
        _ context: CGContext,
        in rect: CGRect,
        top: (CGFloat, CGFloat, CGFloat),
        bottom: (CGFloat, CGFloat, CGFloat)
    ) {
        guard let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(red: bottom.0, green: bottom.1, blue: bottom.2, alpha: 1),
                CGColor(red: top.0, green: top.1, blue: top.2, alpha: 1),
            ] as CFArray,
            locations: [0, 1]
        ) else { return }
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.midX, y: rect.minY),
            end: CGPoint(x: rect.midX, y: rect.maxY),
            options: []
        )
    }

    private static func drawText(
        _ text: String,
        in context: CGContext,
        x: CGFloat,
        y: CGFloat,
        size: CGFloat,
        bold: Bool = false,
        color: CGColor = CGColor(gray: 0.12, alpha: 1)
    ) {
        let font = CTFontCreateWithName(
            bold ? "PingFangSC-Semibold" as CFString : "PingFangSC-Regular" as CFString,
            size,
            nil
        )
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, context)
    }

    /// 按像素宽度折行（逐个字符量，中英文混排也准）。
    private static func wrap(_ text: String, size: CGFloat, maxWidth: CGFloat) -> [String] {
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        var lines: [String] = []
        var current = ""
        for character in text {
            let candidate = current + String(character)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: candidate, attributes: attributes))
            if CTLineGetTypographicBounds(line, nil, nil, nil) > Double(maxWidth), !current.isEmpty {
                lines.append(current)
                current = String(character)
            } else {
                current = candidate
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }
}

// MARK: - 成片检查

enum MediaReport {
    // MARK: MP4

    static func video(
        url: URL,
        fedFrames: Int,
        expectedFrames: Int,
        fps: Int,
        clip: SyntheticClip
    ) async -> [String] {
        var lines: [String] = []
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            return ["FAIL: 成片里没有视频轨"]
        }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard let tables = MP4Tables.read(url: url),
              let video = tables.tracks.first(where: { $0.handler == "vide" }) else {
            return ["FAIL: 读不出成片里的样本表"]
        }

        // 解码成画面，逐帧和原画面比
        var psnrValues: [(frame: Int, value: Double)] = []
        var decodedCount = 0
        if let reader = try? AVAssetReader(asset: asset) {
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            )
            output.alwaysCopiesSampleData = false
            reader.add(output)
            reader.startReading()
            while let sample = output.copyNextSampleBuffer() {
                guard let decoded = CMSampleBufferGetImageBuffer(sample) else { continue }
                let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                guard seconds.isFinite else { continue }
                decodedCount += 1
                let index = min(expectedFrames - 1, max(0, Int((seconds * Double(fps)).rounded())))
                guard let source = clip.makePixelBuffer(index: index) else { continue }
                psnrValues.append((index, Self.psnr(source, decoded)))
            }
        }

        lines.append("=== 编码基准：合成画面 → MP4 ===")
        lines.append("输入: \(clip.width)x\(clip.height)，\(fps) 帧/秒，共 \(expectedFrames) 帧（\(String(format: "%.1f", Double(expectedFrames) / Double(fps))) 秒）")
        lines.append("文件: \(url.path)")
        lines.append("大小: \(bytes) 字节，时长 \(String(format: "%.2f", video.duration)) 秒，平均 \(String(format: "%.2f", video.bitsPerSecond / 1_000_000)) 兆比特/秒")
        lines.append("画面: \(video.width)x\(video.height)，编码 \(video.format)，成片 \(video.sampleCount) 帧（喂进去 \(fedFrames) 帧，解出 \(decodedCount) 帧）")
        lines.append(Self.keyframeLine(video))
        lines.append(Self.dataRateLine(video, configuredBitRate: RecordingOutputRules.bitRate(width: clip.width, height: clip.height, fps: fps)))
        if let largest = video.sizes.max(), !video.sizes.isEmpty {
            lines.append("单帧大小: 最大 \(largest / 1024) KB，平均 \(video.totalBytes / video.sizes.count / 1024) KB")
        }
        for audio in tables.tracks where audio.handler == "soun" {
            lines.append("音频轨: \(audio.format)，\(audio.channels) 声道，\(audio.sampleRate) 赫兹，平均 \(String(format: "%.0f", audio.bitsPerSecond / 1_000)) 千比特/秒")
        }
        if psnrValues.isEmpty {
            lines.append("FAIL: 一帧都解不出来，没法比画质")
        } else {
            let values = psnrValues.map(\.value)
            let worst = psnrValues.min { $0.value < $1.value } ?? psnrValues[0]
            lines.append("画质: 平均 PSNR \(String(format: "%.1f", values.reduce(0, +) / Double(values.count))) 分贝，最低 \(String(format: "%.1f", worst.value)) 分贝（第 \(worst.frame) 帧）")
        }
        return lines
    }

    /// 每秒的数据量：平均、最高的一个 1 秒窗口、峰值是平均的几倍。
    /// 飞书的录屏写了「峰值不超过平均的 1.2 倍」；苹果的写入器对 H.264 不让设这个上限，
    /// 所以把实际峰值量出来，看离 1.2 倍有多远。
    static func dataRateLine(_ video: MP4Tables.Track, configuredBitRate: Int) -> String {
        guard video.duration > 0, !video.sizes.isEmpty else { return "每秒数据量: 量不出（时长为 0）" }
        // 每条样本的起点时刻（timescale 单位），末尾多一格放结束时刻
        var starts = [Int](repeating: 0, count: video.sizes.count + 1)
        for index in 0..<video.sizes.count where index < video.durations.count {
            starts[index + 1] = starts[index] + video.durations[index]
        }
        var largest = 0
        var running = 0
        var first = 0
        for end in 0..<video.sizes.count {
            running += video.sizes[end]
            while first <= end, starts[end + 1] - starts[first] > video.timescale {
                running -= video.sizes[first]
                first += 1
            }
            largest = max(largest, running)
        }
        let peakBits = Double(largest) * 8
        // 飞书的上限是按「设定的码率」算的：内容好压缩时实际平均会比设定值低不少，
        // 所以要同时给出「峰值是设定的几倍」，才是能和飞书对得上的那个数。
        let ofConfigured = configuredBitRate > 0 ? peakBits / Double(configuredBitRate) : 0
        return "每秒数据量: 平均 \(String(format: "%.2f", video.bitsPerSecond / 1_000_000)) 兆比特/秒，最高的 1 秒窗口 \(String(format: "%.2f", peakBits / 1_000_000)) 兆比特/秒，是设定码率（\(String(format: "%.2f", Double(configuredBitRate) / 1_000_000))）的 \(String(format: "%.2f", ofConfigured)) 倍，是实际平均的 \(String(format: "%.2f", peakBits / video.bitsPerSecond)) 倍（飞书写的是不超过设定码率的 1.2 倍）"
    }

    static func keyframeLine(_ video: MP4Tables.Track) -> String {
        let sync = video.syncSamples
        let shown = sync.prefix(6).map { String(format: "%.2f", video.startTime(ofSample: $0 - 1)) }
            .joined(separator: " / ")
        let gaps = video.syncGaps
        let detail: String
        if sync.count == video.sampleCount {
            detail = "（每一帧都是关键帧）"
        } else if gaps.isEmpty {
            detail = "（全片只有这一个）"
        } else {
            let distinct = Array(Set(gaps)).sorted()
            let seconds = Double(gaps.reduce(0, +)) / Double(gaps.count)
                * Double(video.durations.first ?? 0) / Double(video.timescale)
            let frames = distinct.map { String($0) }.joined(separator: " / ")
            detail = "（相邻间隔 \(frames) 帧，平均 \(String(format: "%.2f", seconds)) 秒）"
        }
        return "关键帧: \(sync.count) 个，出现在 \(shown)\(sync.count > 6 ? " …" : "") 秒\(detail)"
    }

    /// PSNR（峰值信噪比，分贝）：成片和原画面逐像素比。40 以上肉眼基本看不出差别，35 左右能看到轻微模糊。
    /// 隔一个像素取一个样：数值够稳，算得也快。
    static func psnr(_ source: CVPixelBuffer, _ decoded: CVPixelBuffer) -> Double {
        let width = min(CVPixelBufferGetWidth(source), CVPixelBufferGetWidth(decoded))
        let height = min(CVPixelBufferGetHeight(source), CVPixelBufferGetHeight(decoded))
        guard width > 0, height > 0 else { return 0 }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(decoded, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(decoded, .readOnly)
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let sourceBase = CVPixelBufferGetBaseAddress(source)?.assumingMemoryBound(to: UInt8.self),
              let decodedBase = CVPixelBufferGetBaseAddress(decoded)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let sourceStride = CVPixelBufferGetBytesPerRow(source)
        let decodedStride = CVPixelBufferGetBytesPerRow(decoded)
        var total = 0.0
        for y in stride(from: 0, to: height, by: 2) {
            let sourceRow = sourceBase + y * sourceStride
            let decodedRow = decodedBase + y * decodedStride
            for x in stride(from: 0, to: width, by: 2) {
                for channel in 0..<3 {
                    let delta = Int(sourceRow[x * 4 + channel]) - Int(decodedRow[x * 4 + channel])
                    total += Double(delta * delta)
                }
            }
        }
        let meanSquare = total / Double(((width + 1) / 2) * ((height + 1) / 2) * 3)
        return meanSquare <= 0 ? 99 : 10 * log10(255 * 255 / meanSquare)
    }

    // MARK: GIF

    static func gif(url: URL, source: URL, elapsed: TimeInterval, frameRate: Int) async -> [String] {
        var lines: [String] = []
        guard let data = try? Data(contentsOf: url) else { return ["FAIL: GIF 读不出来"] }
        guard let structure = Self.parseGIF(data) else { return ["FAIL: GIF 结构读不懂"] }
        let bytes = data.count
        let partial = structure.frameCount - structure.fullFrames
        let partialShare = partial > 0
            ? Double(structure.partialPixels) / Double(partial * structure.width * structure.height)
            : 0

        lines.append("=== 编码基准：MP4 → GIF ===")
        lines.append("文件: \(url.path)")
        lines.append("大小: \(bytes) 字节（\(String(format: "%.0f", Double(bytes) / 1024)) KB）" + (elapsed > 0 ? "，导出耗时 \(String(format: "%.1f", elapsed)) 秒" : "，现成文件"))
        lines.append("画面: \(structure.width)x\(structure.height)，\(structure.frameCount) 帧，总时长 \(String(format: "%.2f", structure.totalSeconds)) 秒")
        let delayText = structure.delayHistogram.map { "\(String(format: "%.2f", Double($0.key) / 100)) 秒×\($0.value)" }.joined(separator: "，")
        lines.append("每帧停留: \(delayText)")
        lines.append("循环: \(structure.loop.map { $0 == 0 ? "无限循环" : "循环 \($0) 次" } ?? "不循环")")
        let tableText = structure.localTableFrames > 0
            ? "每帧自带色表 \(structure.localTableFrames) 帧（\(structure.smallestLocalColors)–\(structure.largestLocalColors) 色）"
            : "没有逐帧色表"
        lines.append(
            "色表: 全局色表 \(structure.globalColors) 色；\(tableText)；"
            + "整帧画面 \(structure.fullFrames) 帧、只存变化区域的 \(partial) 帧"
            + (structure.keepAliveFrames > 0 ? "（其中有 \(structure.keepAliveFrames) 帧是 1×1 的保活帧）" : "")
            + (partial > 0 ? "（这些帧平均占画面 \(String(format: "%.0f", partialShare * 100))%）" : "")
        )

        // 画质：用系统的图片解码器把 GIF 每一帧还原出来，和源视频同一时刻的画面比。
        // 比两种时刻：一种是这一帧在 GIF 里实际停留到的时刻（看的人看到的就是它），
        // 一种是它本该出现的时刻（第 k 帧本该在 k/帧率 秒）——两者的差就是「播放快慢」带来的误差。
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return lines + ["FAIL: 系统图片解码器打不开这个 GIF"]
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var shown: [Double] = []
        var nominal: [Double] = []
        var colorCounts: [(frame: Int, colors: Int)] = []
        var seconds = 0.0
        for index in 0..<CGImageSourceGetCount(imageSource) {
            defer { seconds += Double(structure.delays[min(index, structure.delays.count - 1)]) / 100 }
            guard let frame = CGImageSourceCreateImageAtIndex(imageSource, index, nil),
                  let frameBytes = Self.bgraBytes(of: frame, width: structure.width, height: structure.height, quality: .none) else {
                continue
            }
            if let sourceBytes = Self.sourceBytes(
                generator, at: seconds, width: structure.width, height: structure.height
            ) {
                shown.append(Self.psnr(sourceBytes, frameBytes, width: structure.width, height: structure.height))
            }
            let intended = Double(index) / Double(max(1, frameRate))
            if abs(intended - seconds) < 0.001, let last = shown.last {
                nominal.append(last)
            } else if let sourceBytes = Self.sourceBytes(
                generator, at: intended, width: structure.width, height: structure.height
            ) {
                nominal.append(Self.psnr(sourceBytes, frameBytes, width: structure.width, height: structure.height))
            }
            if index == 0 || index == structure.frameCount / 2 {
                colorCounts.append((index, Self.colorCount(frameBytes)))
            }
        }
        if shown.isEmpty {
            lines.append("FAIL: 一帧都解不出来，没法比画质")
        } else {
            let worst = shown.min() ?? shown[0]
            lines.append("画质: 平均 PSNR \(String(format: "%.1f", shown.reduce(0, +) / Double(shown.count))) 分贝，最低 \(String(format: "%.1f", worst)) 分贝")
            if !nominal.isEmpty {
                lines.append("按本该出现的时刻再比一次: 平均 PSNR \(String(format: "%.1f", nominal.reduce(0, +) / Double(nominal.count))) 分贝（和上一行差得越多，说明播放快慢偏得越多）")
            }
        }
        // 换一种缩图法的参照再比一次：源画面用 Lanczos 缩图（新引擎读帧用的就是它）。
        // 上面两行用的系统缩图，和新引擎的缩图法不同，拿它量新引擎会把「缩图方法的差别」也算成误差；
        // 各拿和自己同款的参照比，量出来的才是纯粹的压缩误差。
        if let compressed = await lanczosReferencePSNR(
            imageSource: imageSource, source: source, structure: structure
        ), !compressed.isEmpty {
            let worst = compressed.min() ?? compressed[0]
            lines.append("只算压缩误差（参照改用 Lanczos 缩图）: 平均 PSNR \(String(format: "%.1f", compressed.reduce(0, +) / Double(compressed.count))) 分贝，最低 \(String(format: "%.1f", worst)) 分贝，比了 \(compressed.count) 帧")
        }
        if !colorCounts.isEmpty {
            lines.append("实际用到的颜色数: " + colorCounts.map { "第 \($0.frame) 帧 \($0.colors) 色" }.joined(separator: "，"))
        }
        return lines
    }

    /// 源视频按 GIF 自己的帧数节奏抽帧、用 Lanczos 缩到 GIF 的尺寸，和 GIF 的第 k 帧逐帧比。
    /// 帧率按「帧数 ÷ 源时长」推：120 帧 8 秒就是 15 帧，96 帧就是 12 帧。
    private static func lanczosReferencePSNR(
        imageSource: CGImageSource,
        source: URL,
        structure: GIFStructure
    ) async -> [Double]? {
        let frameCount = structure.frameCount
        let asset = AVURLAsset(url: source)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 else { return nil }
        let rate = max(1, Int((Double(frameCount) / duration).rounded()))
        guard let reader = GIFFrameReader(
            asset: asset, track: track, duration: duration, begin: 0, end: duration, frameRate: rate,
            width: structure.width, height: structure.height
        ) else { return nil }
        var scores: [Double] = []
        _ = reader.read { pixels, bytesPerRow in
            let index = scores.count
            guard index < frameCount,
                  let frame = CGImageSourceCreateImageAtIndex(imageSource, index, nil),
                  let decoded = bgraBytes(of: frame, width: structure.width, height: structure.height, quality: .none) else {
                return
            }
            scores.append(psnr(pixels: pixels, bytesPerRow: bytesPerRow, decoded, width: structure.width, height: structure.height))
        }
        return scores
    }

    private static func psnr(pixels: UnsafePointer<UInt8>, bytesPerRow: Int, _ decoded: [UInt8], width: Int, height: Int) -> Double {
        var total = 0.0
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let offset = (y * width + x) * 4
                let sourceOffset = y * bytesPerRow + x * 4
                for channel in 0..<3 {
                    let delta = Int(pixels[sourceOffset + channel]) - Int(decoded[offset + channel])
                    total += Double(delta * delta)
                }
            }
        }
        let meanSquare = total / Double(((width + 1) / 2) * ((height + 1) / 2) * 3)
        return meanSquare <= 0 ? 99 : 10 * log10(255 * 255 / meanSquare)
    }

    /// 源视频在某个时刻的画面，缩到 GIF 的尺寸（缩小用高质量插值，当成「标准答案」）
    private static func sourceBytes(
        _ generator: AVAssetImageGenerator,
        at seconds: Double,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        guard let image = try? generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) else {
            return nil
        }
        return bgraBytes(of: image, width: width, height: height, quality: .high)
    }

    struct GIFStructure {
        var width = 0
        var height = 0
        var globalColors = 0
        var loop: Int?
        var frameCount = 0
        var fullFrames = 0
        /// 不满一整幅的那些帧，矩形面积合计（像素）
        var partialPixels = 0
        /// 自带局部色表的帧数，和这些色表的格数（最少、最多）
        var localTableFrames = 0
        var smallestLocalColors = 0
        var largestLocalColors = 0
        /// 1×1 的保活帧：画面没变时只写一个看不见的小帧，占住这一帧该停的时间
        var keepAliveFrames = 0
        var delays: [Int] = []
        var delayHistogram: [(key: Int, value: Int)] = []
        var totalSeconds = 0.0
    }

    /// 自己解析 GIF 的文件结构（不经过系统的图片解码器）：尺寸、色表、循环设置、每帧的停留时间和矩形。
    static func parseGIF(_ data: Data) -> GIFStructure? {
        let bytes = [UInt8](data)
        guard bytes.count > 13, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 else { return nil }
        var cursor = 13
        var structure = GIFStructure()
        structure.width = Int(bytes[6]) | Int(bytes[7]) << 8
        structure.height = Int(bytes[8]) | Int(bytes[9]) << 8
        let flags = bytes[10]
        if flags & 0x80 != 0 {
            structure.globalColors = 2 << Int(flags & 0x07)
            cursor += structure.globalColors * 3
        }

        func byte() -> Int {
            guard cursor < bytes.count else { return -1 }
            cursor += 1
            return Int(bytes[cursor - 1])
        }
        func word() -> Int {
            guard cursor + 1 < bytes.count else { cursor += 2; return -1 }
            let value = Int(bytes[cursor]) | Int(bytes[cursor + 1]) << 8
            cursor += 2
            return value
        }
        func skipSubBlocks() -> Bool {
            while true {
                let size = byte()
                if size <= 0 { return size == 0 }
                cursor += size
                if cursor > bytes.count { return false }
            }
        }

        var pendingDelay = 0
        while cursor < bytes.count {
            switch byte() {
            case 0x3B:
                cursor = bytes.count
            case 0x21:
                let label = byte()
                if label == 0xF9 {
                    cursor += 1
                    cursor += 1  // packed：处置方式 + 透明色标记，这里不用
                    pendingDelay = word()
                    cursor += 1
                    cursor += 1
                } else if label == 0xFF {
                    // 应用扩展：只有 "NETSCAPE2.0" 关心，它带的是循环次数
                    let blockSize = byte()
                    let identifierStart = cursor
                    cursor += max(0, blockSize)
                    var content: [UInt8] = []
                    while true {
                        let size = byte()
                        if size <= 0 { break }
                        for offset in 0..<size where cursor + offset < bytes.count {
                            content.append(bytes[cursor + offset])
                        }
                        cursor += size
                    }
                    let isNetscape = blockSize == 11
                        && identifierStart + 10 < bytes.count
                        && bytes[identifierStart] == 0x4E && bytes[identifierStart + 1] == 0x45
                        && bytes[identifierStart + 2] == 0x54 && bytes[identifierStart + 10] == 0x30
                    if isNetscape {
                        structure.loop = content.count >= 3 ? Int(content[1]) | Int(content[2]) << 8 : 0
                    }
                } else {
                    guard skipSubBlocks() else { return nil }
                }
            case 0x2C:
                _ = word()
                _ = word()
                let width = word()
                let height = word()
                let packed = byte()
                if packed & 0x80 != 0 {
                    let colors = 2 << Int(packed & 0x07)
                    structure.localTableFrames += 1
                    structure.smallestLocalColors = structure.smallestLocalColors == 0
                        ? colors
                        : min(structure.smallestLocalColors, colors)
                    structure.largestLocalColors = max(structure.largestLocalColors, colors)
                    cursor += colors * 3
                }
                cursor += 1
                guard skipSubBlocks() else { return nil }
                structure.frameCount += 1
                if width <= 1, height <= 1 {
                    structure.keepAliveFrames += 1
                }
                if width == structure.width, height == structure.height {
                    structure.fullFrames += 1
                } else {
                    structure.partialPixels += width * height
                }
                structure.delays.append(pendingDelay)
            default:
                return nil
            }
        }
        guard structure.frameCount > 0 else { return nil }
        let counts = Dictionary(grouping: structure.delays, by: { $0 }).mapValues(\.count)
        structure.delayHistogram = counts.sorted { $0.key < $1.key }
        structure.totalSeconds = Double(structure.delays.reduce(0, +)) / 100
        return structure
    }

    /// 把一张图原样画进内存（BGRA，行 0 是最上面一行），需要缩小时按 `quality` 插值。
    ///
    /// 色彩空间沿用图片自己的：不换算，像素值原样进出。视频帧解码出来带的是 709 色彩空间，
    /// 以前一律画进 sRGB 的画布，系统会顺手做一次 709→sRGB 的换算，画面整体亮 10 左右
    /// （2026-12-19 实测：同一帧，原值 117.0，换算后 127.3）。拿它当「标准答案」，量出来的画质是错的。
    private static func bgraBytes(of image: CGImage, width: Int, height: Int, quality: CGInterpolationQuality) -> [UInt8]? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: image.colorSpace ?? SyntheticClip.colorSpace,
            bitmapInfo: SyntheticClip.bitmapInfo
        ) else { return nil }
        context.interpolationQuality = quality
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let data = context.data else { return nil }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    private static func psnr(_ source: [UInt8], _ decoded: [UInt8], width: Int, height: Int) -> Double {
        var total = 0.0
        for y in stride(from: 0, to: height, by: 2) {
            for x in stride(from: 0, to: width, by: 2) {
                let offset = (y * width + x) * 4
                for channel in 0..<3 {
                    let delta = Int(source[offset + channel]) - Int(decoded[offset + channel])
                    total += Double(delta * delta)
                }
            }
        }
        let meanSquare = total / Double(((width + 1) / 2) * ((height + 1) / 2) * 3)
        return meanSquare <= 0 ? 99 : 10 * log10(255 * 255 / meanSquare)
    }

    private static func colorCount(_ bytes: [UInt8]) -> Int {
        var colors = Set<UInt32>()
        var offset = 0
        while offset + 3 < bytes.count {
            if bytes[offset + 3] > 0 {
                colors.insert(UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16)
            }
            offset += 4
        }
        return colors.count
    }
}

// MARK: - MP4 样本表

/// 直接读 MP4 的样本表（不经解码器）：每条轨道有几条样本、每条多长、哪些是关键帧、各占多少字节。
///
/// 解码器吐出来的条数和顺序都不可靠（实测 240 帧的文件会吐 242 条，而且是解码顺序），
/// 样本表才是文件里真实记的账。
struct MP4Tables {
    struct Track {
        var handler = ""
        var format = ""
        var width = 0
        var height = 0
        var channels = 0
        var sampleRate = 0
        var timescale = 1
        /// 每条样本的时长（timescale 单位）
        var durations: [Int] = []
        /// 每条样本的字节数
        var sizes: [Int] = []
        /// 关键帧的序号（从 1 起）
        var syncSamples: [Int] = []

        var sampleCount: Int { durations.count }
        var duration: Double { Double(durations.reduce(0, +)) / Double(timescale) }
        var totalBytes: Int { sizes.reduce(0, +) }
        var bitsPerSecond: Double { duration > 0 ? Double(totalBytes) * 8 / duration : 0 }
        /// 相邻关键帧之间隔了几条样本
        var syncGaps: [Int] { zip(syncSamples, syncSamples.dropFirst()).map { $1 - $0 } }

        /// 第 index 条样本（从 0 起）的起点时刻（秒）
        func startTime(ofSample index: Int) -> Double {
            Double(durations.prefix(max(0, index)).reduce(0, +)) / Double(timescale)
        }
    }

    var tracks: [Track] = []

    static func read(url: URL) -> MP4Tables? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), !data.isEmpty else { return nil }
        var result = MP4Tables()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            func u16(_ offset: Int) -> Int { Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))) }
            func u32(_ offset: Int) -> Int { Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
            func u64(_ offset: Int) -> Int { Int(Int64(bitPattern: UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)))) }
            func tag(_ offset: Int) -> String { String(bytes: raw[offset..<(offset + 4)], encoding: .ascii) ?? "" }

            struct Box {
                var type: String
                var body: Range<Int>
            }
            func boxes(in range: Range<Int>) -> [Box] {
                var boxes: [Box] = []
                var position = range.lowerBound
                while position + 8 <= range.upperBound {
                    var size = u32(position)
                    var header = 8
                    if size == 1 {
                        guard position + 16 <= range.upperBound else { break }
                        size = u64(position + 8)
                        header = 16
                    } else if size == 0 {
                        size = range.upperBound - position
                    }
                    guard size >= header, position + size <= range.upperBound else { break }
                    boxes.append(Box(type: tag(position + 4), body: (position + header)..<(position + size)))
                    position += size
                }
                return boxes
            }
            func first(_ type: String, of boxes: [Box]) -> Box? { boxes.first { $0.type == type } }

            guard let movie = first("moov", of: boxes(in: 0..<raw.count)) else { return }
            for box in boxes(in: movie.body) where box.type == "trak" {
                let trackBoxes = boxes(in: box.body)
                guard let media = first("mdia", of: trackBoxes) else { continue }
                let mediaBoxes = boxes(in: media.body)
                var track = Track()
                if let header = first("mdhd", of: mediaBoxes) {
                    // 版本 1 的时间戳是 64 位，时间刻度往后挪 8 个字节
                    track.timescale = u32(header.body.lowerBound + (raw[header.body.lowerBound] == 1 ? 20 : 12))
                }
                if let handler = first("hdlr", of: mediaBoxes) {
                    track.handler = tag(handler.body.lowerBound + 8)
                }
                guard let info = first("minf", of: mediaBoxes),
                      let table = first("stbl", of: boxes(in: info.body)) else { continue }
                let tables = boxes(in: table.body)

                if let description = first("stsd", of: tables) {
                    let offset = description.body.lowerBound
                    track.format = tag(offset + 12)
                    if track.handler == "vide" {
                        track.width = u16(offset + 40)
                        track.height = u16(offset + 42)
                    } else if track.handler == "soun" {
                        track.channels = u16(offset + 16)
                        track.sampleRate = u32(offset + 24) >> 16
                    }
                }
                if let timing = first("stts", of: tables) {
                    let offset = timing.body.lowerBound
                    for entry in 0..<u32(offset + 4) {
                        let count = u32(offset + 8 + entry * 8)
                        let delta = u32(offset + 12 + entry * 8)
                        track.durations.append(contentsOf: repeatElement(delta, count: count))
                    }
                }
                if let sizes = first("stsz", of: tables) {
                    let offset = sizes.body.lowerBound
                    let constant = u32(offset + 4)
                    let count = u32(offset + 8)
                    if constant > 0 {
                        track.sizes = Array(repeating: constant, count: count)
                    } else {
                        track.sizes = (0..<count).map { u32(offset + 12 + $0 * 4) }
                    }
                }
                if let sync = first("stss", of: tables) {
                    let offset = sync.body.lowerBound
                    track.syncSamples = (0..<u32(offset + 4)).map { u32(offset + 8 + $0 * 4) }
                } else {
                    // 没有 stss 就是每一条都是关键帧
                    track.syncSamples = Array(1...track.sampleCount)
                }
                result.tracks.append(track)
            }
        }
        return result
    }
}
#endif
