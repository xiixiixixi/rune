import AppKit
import CaptureKitSCK
@preconcurrency import CoreImage
import ImageIO
import ScreenCaptureKit
import SwiftUI

@MainActor
final class RuneDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
    private var debugAuditWindow: NSWindow?
    #endif

    /// SCK 可见内容计数（取证用）：nonisolated 侧完成查询，只把 Int 带回主线程。
    nonisolated private static func fetchShareableCounts() async -> (displays: Int, windows: Int, apps: Int) {
        let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true
        )
        return (
            content?.displays.count ?? -1,
            content?.windows.count ?? -1,
            content?.applications.count ?? -1
        )
    }

    #if DEBUG
    /// 快速模式验收报告：把"该写哪儿、不该写哪儿"落成可断言的文本。
    /// 配合 `--audit-quick-copy --audit-save-directory=<空目录>` 使用。
    @MainActor
    private static func quickCopyAuditReport() -> String {
        let saveDirectory = AppPreferences.saveDirectory
        let savedFiles = (try? FileManager.default.contentsOfDirectory(atPath: saveDirectory)) ?? []

        var lines = [
            "saveDirectory=\(saveDirectory)",
            "savedFileCount=\(savedFiles.count)",
            "pasteboardHasImage=\(PinnedScreenshotController.imageFromPasteboard() != nil)",
        ]

        guard let latest = HistoryStore.shared.records.first else {
            lines.append("recordDisposition=<no record>")
            return lines.joined(separator: "\n") + "\n"
        }

        let rendered = HistoryStore.shared.renderedURLForRecord(latest)
        lines.append("recordDisposition=\(latest.disposition.rawValue)")
        lines.append("recordBeautifiedPath=\(latest.beautifiedPath ?? "<nil>")")
        lines.append("recordFilename=\(latest.filename)")
        lines.append("renderedExists=\(FileManager.default.fileExists(atPath: rendered.path))")
        lines.append("renderedPath=\(rendered.path)")
        return lines.joined(separator: "\n") + "\n"
    }
    #endif

    #if DEBUG
    /// 定格帧排除验收：把"浮层已建窗 + 缓存清单早于建窗"这个真实时序复现一遍，
    /// 对比缓存清单 / 全新清单里有没有 Rune 自己，并用同一块屏幕的亮度客观判断
    /// 抓到的帧有没有把浮层的黑蒙版烤进去。
    @MainActor
    private static func runFreezeExclusionAudit() async -> String {
        let myBundleID = Bundle.main.bundleIdentifier ?? ""
        let engine = SCKStillCaptureBackend()
        var lines: [String] = []

        // ① 建窗前先查一次：填满 TTL 缓存（等价于 prewarm / 每 25s 的保温轮询）
        _ = try? await engine.shareableContent()

        // ② 建一块和真浮层同款的蒙版窗
        guard let screen = NSScreen.main else { return "no screen\n" }
        let window = NSWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenPrimary]
        let maskView = NSView(frame: screen.frame)
        maskView.wantsLayer = true
        maskView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.3).cgColor
        window.contentView = maskView
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(400))

        // ③ 缓存清单（应当"没有我们"——这正是排除失效的根因）
        let cached = try? await engine.shareableContent()
        let cachedApps = cached?.content.applications.filter { $0.bundleIdentifier == myBundleID } ?? []
        let cachedWins = cached?.content.windows.filter {
            $0.owningApplication?.bundleIdentifier == myBundleID
        } ?? []
        lines.append("cached.apps=\(cachedApps.count) cached.windows=\(cachedWins.count)")

        // ④ 全新清单（修复后走的就是这条）
        let fresh = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true
        )
        let freshApps = fresh?.applications.filter { $0.bundleIdentifier == myBundleID } ?? []
        let freshWins = fresh?.windows.filter {
            $0.owningApplication?.bundleIdentifier == myBundleID
        } ?? []
        lines.append("fresh.apps=\(freshApps.count) fresh.windows=\(freshWins.count)")

        // ⑤ 用两条路径各抓一帧，比亮度
        func luminance(_ image: CGImage?) -> Double {
            guard let image,
                  let ctx = CGContext(
                    data: nil, width: 64, height: 64, bitsPerComponent: 8,
                    bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return -1 }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            guard let data = ctx.data else { return -1 }
            let p = data.bindMemory(to: UInt8.self, capacity: 64 * 64 * 4)
            var sum = 0.0
            for i in stride(from: 0, to: 64 * 64 * 4, by: 4) {
                sum += (Double(p[i]) + Double(p[i+1]) + Double(p[i+2])) / 3
            }
            return sum / Double(64 * 64)
        }

        func grab(excludingApps: [SCRunningApplication], excludingWindows: [SCWindow]) async -> CGImage? {
            guard let display = fresh?.displays.first else { return nil }
            let filter = !excludingApps.isEmpty
                ? SCContentFilter(display: display, excludingApplications: excludingApps, exceptingWindows: [])
                : SCContentFilter(display: display, excludingWindows: excludingWindows)
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(filter.contentRect.width * scale)
            config.height = Int(filter.contentRect.height * scale)
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }

        let noExclusion = await grab(excludingApps: [], excludingWindows: [])
        let byWindow = await grab(excludingApps: [], excludingWindows: freshWins)
        let byApp = await grab(excludingApps: freshApps, excludingWindows: [])
        lines.append("亮度 无排除=\(String(format: "%.1f", luminance(noExclusion)))")
        lines.append("亮度 按窗口排除=\(String(format: "%.1f", luminance(byWindow)))")
        lines.append("亮度 按应用排除=\(String(format: "%.1f", luminance(byApp)))")

        window.orderOut(nil)
        return lines.joined(separator: "\n") + "\n"
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        ExceptionLogger.install()
        RuneFont.registerBundledFonts()
        AppPreferences.applyAppearance()
        NSApp.setActivationPolicy(.accessory)

        MenuBarPopoverController.shared.setup()

        #if DEBUG
        // 录屏 GIF 导出验收（飞书录屏同款）：用一段真实录屏走真实导出路径，
        // 检查 GIF 的帧数与尺寸。
        if ProcessInfo.processInfo.arguments.contains("--audit-gif-export") {
            Task { @MainActor in
                @MainActor func report(_ text: String) {
                    try? text.write(
                        toFile: "/tmp/rune-gif-audit.txt",
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
                let source = URL(fileURLWithPath: "/tmp/rune-gif-source.mp4")
                guard FileManager.default.fileExists(atPath: source.path) else {
                    report("FAIL: 缺少 /tmp/rune-gif-source.mp4")
                    return
                }
                let model = VideoEditorModel()
                // 走真实加载路径：时长与裁剪区间都是异步加载出来的，
                // 直接塞 sourceURL 会让 trimEnd 停在 0，导出必然失败。
                model.loadVideo(from: source)
                for _ in 0..<80 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if model.duration > 0 { break }
                }
                guard model.duration > 0 else {
                    report("FAIL: 视频时长加载失败")
                    return
                }
                // 分步定位：先看 MP4 管线通不通，再看 GIF 编码
                let mp4URL = await model.exportTrimmed(format: .mp4)
                let mp4Info = mp4URL.map { url -> String in
                    let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                    return "\(url.lastPathComponent) bytes=\(bytes ?? 0)"
                } ?? "nil"
                guard let gifURL = await model.exportTrimmed(format: .gif) else {
                    report("FAIL: GIF 导出返回 nil｜MP4=\(mp4Info)")
                    return
                }
                guard let imageSource = CGImageSourceCreateWithURL(gifURL as CFURL, nil),
                      let frameCount = CGImageSourceGetCount(imageSource) as Int?,
                      frameCount > 0 else {
                    report("FAIL: GIF 读不出来或没有帧")
                    return
                }
                let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
                let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
                let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
                let bytes = (try? FileManager.default.attributesOfItem(atPath: gifURL.path)[.size] as? Int) ?? 0
                report(
                    "PASS: GIF=\(gifURL.lastPathComponent) frames=\(frameCount) "
                    + "size=\(width)x\(height) bytes=\(bytes ?? 0)"
                )
            }
            return
        }

        // 摄像头画面效果离线验收（美颜 / 镜像 / 背景虚化）：不开摄像头，拿一张
        // 现成的人像照片走真实的效果链，每种效果各出一张图，并量每帧耗时。
        if let effectArg = ProcessInfo.processInfo.arguments.first(where: {
            $0.hasPrefix("--audit-camera-effects=")
        }) {
            let sourcePath = String(effectArg.dropFirst("--audit-camera-effects=".count))
            Task { @MainActor in
                var lines: [String] = []
                defer {
                    try? lines.joined(separator: "\n").write(
                        toFile: "/tmp/rune-camera-effects.txt",
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
                guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: sourcePath) as CFURL, nil),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    lines.append("FAIL: 读不出图片 \(sourcePath)")
                    return
                }
                try? FileManager.default.createDirectory(
                    atPath: "/tmp/rune-ui-audit",
                    withIntermediateDirectories: true
                )
                let context = CIContext(options: [
                    .workingColorSpace: NSNull(),
                    .outputColorSpace: NSNull()
                ])
                // 走真实录制路径：1920×1080 的“屏幕帧” + 每帧一块新的摄像头缓冲
                // （640×960，约等于网络摄像头的分辨率）。同一张图反复渲染，Core Image
                // 会直接吃缓存（实测量出假的 0.2 ms），所以计时必须每帧换一块缓冲。
                let screenWidth = 1920
                let screenHeight = 1080
                func makeBuffer(
                    width: Int,
                    height: Int,
                    drawing: (CGContext) -> Void
                ) -> CVPixelBuffer? {
                    var buffer: CVPixelBuffer?
                    let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
                    guard CVPixelBufferCreate(
                        nil, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer
                    ) == kCVReturnSuccess, let buffer else { return nil }
                    CVPixelBufferLockBaseAddress(buffer, [])
                    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                    guard let base = CVPixelBufferGetBaseAddress(buffer),
                          let cg = CGContext(
                              data: base,
                              width: width,
                              height: height,
                              bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                  | CGBitmapInfo.byteOrder32Little.rawValue
                          ) else { return nil }
                    // 不用翻转：位图上下文原点在左下，图像顶行落在 y 最大处，
                    // 而像素缓冲第 0 行正好就是画面最上面一行，方向天然一致。
                    drawing(cg)
                    return buffer
                }
                guard let screen = makeBuffer(width: screenWidth, height: screenHeight, drawing: { cg in
                    cg.setFillColor(CGColor(red: 0.16, green: 0.17, blue: 0.19, alpha: 1))
                    cg.fill(CGRect(x: 0, y: 0, width: screenWidth, height: screenHeight))
                    cg.setFillColor(CGColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1))
                    cg.fill(CGRect(x: 120, y: 120, width: 900, height: 640))
                }) else {
                    lines.append("FAIL: 分配不出屏幕缓冲")
                    return
                }
                var cameraFrames: [CVPixelBuffer] = []
                for _ in 0..<31 {
                    guard let buffer = makeBuffer(width: 640, height: 960, drawing: { cg in
                        cg.draw(cgImage, in: CGRect(x: 0, y: 0, width: 640, height: 960))
                    }) else {
                        lines.append("FAIL: 分配不出摄像头缓冲")
                        return
                    }
                    cameraFrames.append(buffer)
                }
                let cases: [(name: String, effects: RecordingFrameCompositor.CameraEffects)] = [
                    ("original", RecordingFrameCompositor.CameraEffects()),
                    ("mirror", RecordingFrameCompositor.CameraEffects(mirror: true)),
                    ("bokeh", RecordingFrameCompositor.CameraEffects(blurBackground: true)),
                    ("beauty", RecordingFrameCompositor.CameraEffects(beautify: true)),
                    (
                        "all",
                        RecordingFrameCompositor.CameraEffects(
                            beautify: true, mirror: true, blurBackground: true
                        )
                    ),
                ]
                // 画中画小窗在合成帧里的位置（Core Image 坐标：原点在左下）。
                let bubbleRect = CGRect(x: 1441.6, y: 56, width: 422.4, height: 316.8)
                for item in cases {
                    let compositor = RecordingFrameCompositor(cameraEffects: item.effects)
                    compositor.prepare(width: screenWidth, height: screenHeight)
                    // 预热一帧：滤镜首次编译、分割模型加载不摊进每帧耗时。
                    _ = compositor.render(screen: screen, camera: cameraFrames[0])
                    let started = Date()
                    var lastFrame: CVPixelBuffer?
                    for index in 1...30 {
                        lastFrame = compositor.render(screen: screen, camera: cameraFrames[index])
                    }
                    let perFrame = Date().timeIntervalSince(started) * 1000 / 30
                    guard let lastFrame,
                          let bubble = context.createCGImage(CIImage(cvPixelBuffer: lastFrame), from: bubbleRect) else {
                        lines.append("FAIL: \(item.name) 渲染失败")
                        continue
                    }
                    let url = URL(fileURLWithPath: "/tmp/rune-ui-audit/camera-effect-\(item.name).png")
                    guard let destination = CGImageDestinationCreateWithURL(
                        url as CFURL, "public.png" as CFString, 1, nil
                    ) else {
                        lines.append("FAIL: \(item.name) 写不出 PNG")
                        continue
                    }
                    CGImageDestinationAddImage(destination, bubble, nil)
                    CGImageDestinationFinalize(destination)
                    lines.append(
                        "\(item.name): \(String(format: "%.1f", perFrame)) ms/帧（整帧合成）→ \(url.path)"
                    )
                }
                lines.append("PASS")
            }
            return
        }

        // 录屏管线真机验收：真录一段，回头检查文件里的轨道结构。
        // 编码基准走同一扇门：合成画面走真实写入器，不读屏幕。
        let recordingAuditFlags = ProcessInfo.processInfo.arguments
        if recordingAuditFlags.contains("--audit-recording")
            || recordingAuditFlags.contains("--audit-recording-panel")
            || recordingAuditFlags.contains(where: { $0.hasPrefix("--audit-encode") }) {
            Task { @MainActor in
                await RecordingPipelineAudit.run()
            }
            return
        }

        // 屏幕权限取证：对比 TCC 判定与 SCK 实际可见内容（签名失效时两者会分叉）
        if ProcessInfo.processInfo.arguments.contains("--audit-sck-content") {
            Task { @MainActor in
                // SCK 对象本身不跨隔离传递，在 nonisolated 侧先折成 Int 计数
                let counts = await Self.fetchShareableCounts()
                let report = "preflight=\(CGPreflightScreenCaptureAccess()) displays=\(counts.displays) windows=\(counts.windows) apps=\(counts.apps)"
                try? report.write(
                    toFile: "/tmp/rune-sck-content.txt",
                    atomically: true,
                    encoding: .utf8
                )
                NSApp.terminate(nil)
            }
            return
        }

        // Vision OCR 端到端：跑真图、写真结果，验证识别引擎本体。
        // 可用 --audit-ocr-real=/path/to/img.png 指定带文字的图片
        if let ocrArg = ProcessInfo.processInfo.arguments.first(
            where: { $0.hasPrefix("--audit-ocr-real") }
        ) {
            let imageURL = ocrArg.hasPrefix("--audit-ocr-real=")
                ? URL(fileURLWithPath: String(ocrArg.dropFirst("--audit-ocr-real=".count)))
                : Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                )
            Task {
                @MainActor func report(_ text: String) {
                    try? text.write(
                        toFile: "/tmp/rune-ocr-real.txt",
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
                guard let imageURL, let image = NSImage(contentsOf: imageURL),
                      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    report("FAIL: 找不到测试图")
                    return
                }
                do {
                    let analysis = try await OCRService.shared.analyzeCapture(in: cg)
                    let text = analysis.text ?? ""
                    let sample = text.prefix(80)
                    report(
                        "PASS: 文字块 \(analysis.textBlockCount)｜链接 \(analysis.links.count)｜"
                        + "条码 \(analysis.barcodes.count)｜敏感信息 \(analysis.sensitiveMatches.count)｜"
                        + "\(sample)…"
                    )
                } catch {
                    report("FAIL: \(error.localizedDescription)")
                }
            }
            return
        }

        // 标签（飞书同款指向气泡）渲染验收：造一张测试图 + 落一个标签，
        // 走成品烘焙同一条路径（AnnotationDrawing），把结果写盘人工检查。
        if ProcessInfo.processInfo.arguments.contains("--audit-tag") {
            Task { @MainActor in
                @MainActor func report(_ text: String) {
                    try? text.write(
                        toFile: "/tmp/rune-tag-audit.txt",
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
                guard let imageURL = Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                ), let image = NSImage(contentsOf: imageURL),
                      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    report("FAIL: 找不到测试图")
                    return
                }
                let size = CGSize(width: cg.width, height: cg.height)
                let anchor = CGPoint(x: 0.3, y: 0.55)
                let item = AnnotationItem(
                    tool: .tag,
                    rect: AnnotationTagMetrics.defaultRect(
                        anchor: anchor,
                        imageSize: size,
                        text: "这里有问题"
                    ),
                    points: [anchor],
                    swatch: .coral,
                    strokeWidth: 2,
                    text: "这里有问题",
                    textLineHeight: AnnotationTagMetrics.normalizedLineHeight(imagePixelHeight: size.height)
                )
                guard let ctx = CGContext(
                    data: nil,
                    width: cg.width,
                    height: cg.height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                ) else {
                    report("FAIL: 建不了画布")
                    return
                }
                ctx.draw(cg, in: CGRect(origin: .zero, size: size))
                AnnotationDrawing.draw([item], in: ctx, canvasSize: size, sourceImage: cg)
                guard let out = ctx.makeImage(),
                      let dest = CGImageDestinationCreateWithURL(
                        URL(fileURLWithPath: "/tmp/rune-tag-audit.png") as CFURL,
                        "public.png" as CFString,
                        1,
                        nil
                      ) else {
                    report("FAIL: 出不了图")
                    return
                }
                CGImageDestinationAddImage(dest, out, nil)
                _ = CGImageDestinationFinalize(dest)
                report("PASS: 标签已渲染 → /tmp/rune-tag-audit.png")
            }
            return
        }

        // 标注渲染对照：按说明文件把几笔标注画到空白画布上写出 PNG。不读屏幕、不开窗口，
        // 走成品烘焙同一条路径（AnnotationDrawing），用来出「改之前 → 改之后」的图和飞书的出图逐像素比。
        if let specArgument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--audit-annotation-input=") }) {
            let specPath = String(specArgument.dropFirst("--audit-annotation-input=".count))
            Task { @MainActor in
                @MainActor func report(_ text: String) {
                    try? text.write(
                        toFile: "/tmp/rune-annotation-input.txt",
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
                do {
                    let result = try AnnotationRenderAudit.runInput(specPath: specPath)
                    report("PASS: \(result)")
                } catch {
                    report("FAIL: \(error.localizedDescription)")
                }
            }
            return
        }
        if let specArgument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--audit-annotation-render=") }) {
            let specPath = String(specArgument.dropFirst("--audit-annotation-render=".count))
            Task { @MainActor in
                @MainActor func report(_ text: String) {
                    try? text.write(
                        toFile: "/tmp/rune-annotation-render.txt",
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
                do {
                    let result = try AnnotationRenderAudit.run(specPath: specPath)
                    report("PASS: \(result)")
                } catch {
                    report("FAIL: \(error.localizedDescription)")
                }
            }
            return
        }
        // 编辑器对照：同一批标注交给编辑器里真正用的 SwiftUI 视图离屏画出来。同样不读屏幕、不开窗口。
        if let specArgument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--audit-annotation-editor=") }) {
            let specPath = String(specArgument.dropFirst("--audit-annotation-editor=".count))
            Task { @MainActor in
                @MainActor func report(_ text: String) {
                    try? text.write(
                        toFile: "/tmp/rune-annotation-editor.txt",
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
                do {
                    let result = try AnnotationRenderAudit.runEditor(specPath: specPath)
                    report("PASS: \(result)")
                } catch {
                    report("FAIL: \(error.localizedDescription)")
                }
            }
            return
        }
#endif

        #if DEBUG
        // 选区链路 E2E：跳过 Carbon 热键（键盘注入在这台机器上触发不了热键），
        // 直接走 performCapture(.main)，其余与热键路径完全一致。用于验证
        // 未激活状态下第一下点击是否送达（acceptsFirstMouse 修复）。
        if ProcessInfo.processInfo.arguments.contains("--audit-select") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Task { @MainActor in
                    // 先把屏幕清单焐热再唤起截图：用户平时用的 Rune 常驻后台、
                    // 每 25 秒保温一次，唤起时清单都是热的——选区浮层走"先定格
                    // 再露面"那条路。不焐热测到的是冷启动的兜底路径。
                    await CaptureOrchestrator.shared.warmEngineForAudit()
                    await CaptureOrchestrator.shared.performCapture(.main, on: NSScreen.main)
                }
            }
            return
        }

        // 滚动长图真链路 E2E：可指定独立的本地测试进程和精确选区，
        // 不必占用浏览器。只写 /tmp 报告，结束时取消，不落历史记录。
        let auditArguments = ProcessInfo.processInfo.arguments
        let usesScrollFixture = auditArguments.contains("--audit-scroll-fixture")
        if usesScrollFixture
            || auditArguments.contains("--audit-scroll-real")
            || auditArguments.contains("--audit-scroll-real-full") {
            let capturesFullPage = usesScrollFixture || auditArguments.contains("--audit-scroll-real-full")
            // 必须在捕获开始前设置：stop() 里的验收早返回分支靠它决定
            // 是"写完图就退出"还是"继续把结果条留在屏幕上"。
            let keepOpen = auditArguments.contains("--audit-scroll-keep-open")
            ScrollCaptureController.keepsAuditResultBarOpen = keepOpen
            let sourcePID = auditArguments.first(where: { $0.hasPrefix("--audit-scroll-source-pid=") })
                .flatMap { pid_t(String($0.dropFirst("--audit-scroll-source-pid=".count))) }
            let regionNumbers = auditArguments.first(where: { $0.hasPrefix("--audit-scroll-region=") })
                .map { $0.dropFirst("--audit-scroll-region=".count).split(separator: ",").compactMap { Double($0) } }
            let specifiedRegion: CGRect? = regionNumbers.flatMap { values in
                guard values.count == 4, values[2] > 0, values[3] > 0 else { return nil }
                return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            }
            let sourceApplication = sourcePID.flatMap(NSRunningApplication.init(processIdentifier:))
                ?? (usesScrollFixture ? nil : NSWorkspace.shared.runningApplications.first {
                    $0.bundleIdentifier == "com.google.Chrome"
                } ?? NSWorkspace.shared.frontmostApplication)
            let reportPath = usesScrollFixture
                ? "/tmp/rune-scroll-fixture.txt"
                : "/tmp/rune-scroll-real.txt"
            let imagePath = usesScrollFixture
                ? "/tmp/rune-scroll-fixture.png"
                : (capturesFullPage ? "/tmp/rune-scroll-real-full.png" : "/tmp/rune-scroll-real.png")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Task { @MainActor in
                    if usesScrollFixture && (sourcePID == nil || sourceApplication == nil || specifiedRegion == nil) {
                        try? "FAIL: 本地测试需要有效的 --audit-scroll-source-pid 和 --audit-scroll-region\n".write(
                            toFile: reportPath,
                            atomically: true,
                            encoding: .utf8
                        )
                        NSApp.terminate(nil)
                        return
                    }
                    guard let screen = NSScreen.main else {
                        try? "FAIL: 找不到主屏".write(
                            toFile: reportPath,
                            atomically: true,
                            encoding: .utf8
                        )
                        NSApp.terminate(nil)
                        return
                    }
                    let defaultTarget = capturesFullPage
                        ? CGRect(
                            x: screen.frame.minX + 40,
                            y: 160,
                            width: max(320, screen.frame.width - 80),
                            height: max(240, min(800, screen.frame.height - 280))
                        )
                        : CGRect(
                            x: screen.frame.minX + 250,
                            y: 210,
                            width: max(320, min(960, screen.frame.width - 300)),
                            height: max(240, min(470, screen.frame.height - 270))
                        )
                    let target = specifiedRegion ?? defaultTarget
                    let source = sourceApplication.map {
                        CaptureSource(
                            bundleIdentifier: $0.bundleIdentifier,
                            applicationName: $0.localizedName ?? "前台应用",
                            windowTitle: nil,
                            processID: $0.processIdentifier
                        )
                    }
                    let controller = ScrollCaptureController.shared
                    let auditImageURL = URL(fileURLWithPath: imagePath)
                    try? FileManager.default.removeItem(at: auditImageURL)
                    try? FileManager.default.removeItem(atPath: reportPath)

                    // 渐进报告：每轮都把当前进度写进报告文件。
                    // 只在结束时写的话，跑到一半卡住就只能看到"没有报告"，
                    // 分不清是根本没启动还是跑到一半卡死。
                    @MainActor
                    func writeProgressReport(final: Bool) {
                        let wroteAuditImage = FileManager.default.fileExists(atPath: auditImageURL.path)
                        let completedByController = !controller.isActive
                            && controller.statusMessage.hasPrefix("验收长图已生成")
                        let report = "completed=\(completedByController) mode=\(controller.mode.rawValue) "
                            + "frames=\(controller.capturedFrameCount) "
                            + "height=\(controller.stitchedHeight) "
                            + "image=\(wroteAuditImage ? auditImageURL.path : "FAIL") "
                            + "elapsed=\(Int(Date().timeIntervalSince(auditStartedAt)))s "
                            + "status=\(controller.statusMessage)"
                        try? report.write(
                            toFile: reportPath,
                            atomically: true,
                            encoding: .utf8
                        )
                    }
                    let auditStartedAt = Date()
                    writeProgressReport(final: false)

                    await ScrollCaptureController.shared.start(
                        on: screen,
                        presetRegion: target,
                        source: source
                    )
                    writeProgressReport(final: false)
                    if controller.isAwaitingStart {
                        if capturesFullPage {
                            controller.configureAuditImageOutput(to: auditImageURL)
                        }
                        // 已授权辅助功能时默认就是自动滚动（飞书同款）；没授权才会
                        // 是手动，无人值守的审计在这里显式切一次自动。
                        if controller.mode != .automatic {
                            controller.toggleMode()
                        }
                        if auditArguments.contains("--audit-scroll-idle") {
                            // 只停在「开始滚动」之前：控制条留 9 秒就退出，不开始捕获，
                            // 供外部截图核对控制条和「帮助」卡片（浮层不进屏幕截图，
                            // 所以由这里把控制条自己画出来；外部在 3 秒前后点「?」）。
                            try? await Task.sleep(for: .seconds(2))
                            ScrollCaptureStatusBarController.shared.auditSnapshotControlBar(
                                to: "/tmp/rune-ui-audit/scroll-bar.png")
                            try? await Task.sleep(for: .seconds(3))
                            ScrollCaptureStatusBarController.shared.auditSnapshotControlBar(
                                to: "/tmp/rune-ui-audit/scroll-help.png")
                            try? await Task.sleep(for: .seconds(3))
                            try? await Task.sleep(for: .seconds(9))
                            controller.cancel()
                            writeProgressReport(final: true)
                            NSApp.terminate(nil)
                            return
                        }
                        await controller.beginCapture()
                        if capturesFullPage {
                            // 整页跑完可能要两三分钟（1.9 万像素的页面约 130 多拍），
                            // 无人值守验收的等待上限必须盖得住，否则跑到一半就被取消。
                            let maximumChecks = usesScrollFixture ? 360 : 600
                            for _ in 0..<maximumChecks where controller.isActive {
                                if usesScrollFixture && controller.mode == .manual { break }
                                try? await Task.sleep(for: .milliseconds(500))
                                writeProgressReport(final: false)
                            }
                        } else {
                            try? await Task.sleep(for: .seconds(7))
                        }
                    }
                    // 兜底：控制器自己没落盘的话，这里再写一次成品长图。
                    if !FileManager.default.fileExists(atPath: auditImageURL.path) {
                        _ = controller.writeAuditImage(to: auditImageURL)
                    }
                    writeProgressReport(final: true)
                    if controller.isActive {
                        controller.cancel()
                    }
                    if !ScrollCaptureController.keepsAuditResultBarOpen {
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }
        #endif

        // M1 §5：改用 Carbon RegisterEventHotKey，不再需要辅助功能权限，直接注册。
        ShortcutService.shared.registerAll()

        // 后台预热截图引擎（屏幕清单缓存 + 采集管线），首次截图免卡顿
        CaptureOrchestrator.shared.prewarm()

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--audit-ocr-style") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                OCRResultPanelController.shared.show(
                    result: OCRResult(text: "识别结果视觉自检：Rune 0.5.6\nMana 风格白卡片 + 细边框 + 橙红点缀。", barcodes: [])
                )
                DebugAuditSnapshot.captureAfter("ocr-style.png", delay: 1.2)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-burst-style") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                BurstSetupPanelController.shared.show(regionSizeText: "1280×720", presetMode: .fixedCount) { _ in }
                DebugAuditSnapshot.captureAfter("burst-style.png", delay: 1.2)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-menu-style") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MenuBarPopoverController.shared.openPopover()
                DebugAuditSnapshot.captureAfter("menu-style.png", delay: 1.2)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-font") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                RuneFont.runFontSelfTest()
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-update-window") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let update = RuneUpdate(
                    version: "0.8.0",
                    notes: "新增可搜索的素材库\n改进截图与录屏的整理和复用体验\n修复若干稳定性问题",
                    releasePageURL: URL(string: "https://github.com/xiixiixixi/rune/releases/latest")!,
                    downloadURL: URL(string: "https://github.com/xiixiixixi/rune/releases/latest/download/Rune-latest.zip")
                )
                UpdateWindowController.shared.present(
                    update,
                    currentVersion: "0.7.5",
                    on: NSScreen.main
                )
                DebugAuditSnapshot.captureAfter("update-window-redesign.png", delay: 1.2)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-update-e2e") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                UpdateService.runEndToEndUpdate()
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-update-flow") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                UpdateService.runUpdateFlowSelfTest()
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-pin-drag") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                PinnedScreenshotController.shared.runPinDragSelfTest()
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-permission-state") {
            let state = CGPreflightScreenCaptureAccess() ? "granted" : "denied"
            try? state.write(
                to: URL(fileURLWithPath: "/tmp/rune-screen-permission-state.txt"),
                atomically: true,
                encoding: .utf8
            )
            NSApp.terminate(nil)
        } else if ProcessInfo.processInfo.arguments.contains("--audit-ax-state") {
            let state = UIElementDetector.isTrusted ? "granted" : "denied"
            try? state.write(
                to: URL(fileURLWithPath: "/tmp/rune-accessibility-state.txt"),
                atomically: true,
                encoding: .utf8
            )
            NSApp.terminate(nil)
        } else if ProcessInfo.processInfo.arguments.contains("--audit-permission-redesign") {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let targetScreen = ProcessInfo.processInfo.arguments.contains("--audit-secondary")
                    ? NSScreen.screens.dropFirst().first
                    : NSScreen.main
                ScreenCapturePermissionController.shared.showForAudit(
                    purpose: .burst,
                    on: targetScreen
                )
                DebugAuditSnapshot.captureAfter("30-permission-redesign.png", delay: 1.1)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-permission-current") {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let alert = NSAlert()
                alert.messageText = "需要屏幕录制权限"
                alert.informativeText = "Rune 需要屏幕录制权限才能截图。请在系统设置的「隐私与安全性 > 屏幕与系统音频录制」中允许“Rune”，然后重新打开 Rune。"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "打开系统设置")
                alert.addButton(withTitle: "以后再说")
                alert.runModal()
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-burst-interactive") {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                BurstSetupPanelController.shared.show(
                    regionSizeText: "1280×720",
                    presetMode: .fixedCount
                ) { mode in
                    BurstLiveBarController.shared.show(
                        mode: mode,
                        auditAllowsInteraction: true
                    ) {
                        guard let source = Bundle.main.url(
                            forResource: "mac-asset-3",
                            withExtension: "jpg",
                            subdirectory: "Backgrounds/mac"
                        ) else { return }
                        let directory = FileManager.default.temporaryDirectory
                            .appendingPathComponent("Rune 连拍交互验收", isDirectory: true)
                        try? FileManager.default.removeItem(at: directory)
                        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        for index in 1...12 {
                            let target = directory.appendingPathComponent(
                                String(format: "连拍_%03d.png", index)
                            )
                            try? FileManager.default.copyItem(at: source, to: target)
                        }
                        BurstReviewWindowController.shared.show(directory: directory)
                    }
                }
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-burst-real") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Task {
                    await BurstCaptureController.shared.prepareAndBegin(
                        presetMode: .fixedCount,
                        on: NSScreen.main
                    )
                }
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-screenshot-real") {
            // 可延迟唤起选区浮层：用来验证"唤起之后才打开的窗口"能不能被认出来
            // （窗口清单缓存过期 → 高亮认错窗口的老毛病）。
            let delay = ProcessInfo.processInfo.arguments
                .first(where: { $0.hasPrefix("--audit-screenshot-delay=") })
                .flatMap { Double($0.dropFirst("--audit-screenshot-delay=".count)) }
                ?? 0.4
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                Task {
                    await CaptureOrchestrator.shared.performCapture(.main, on: NSScreen.main)
                }
                DebugAuditSnapshot.captureWindowLayoutAfter("screenshot-real-layout.txt", delay: 3)
                DebugAuditSnapshot.captureAfter("screenshot-real.png", delay: 3)
            }
            // 先把屏幕清单缓存焐热：模拟"应用常驻后台、用户隔一会儿才唤起截图"。
            // 不焐热的话缓存是冷的，唤起时现查就看不出"清单过期"的问题了。
            CaptureOrchestrator.shared.prewarm()
        } else if ProcessInfo.processInfo.arguments.contains("--audit-ocr") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let result = OCRResult(
                    text: "Rune 让截图更轻、更快。\n识别后的文字可以在这里修正，再复制到剪贴板。",
                    barcodes: ["https://github.com/xiixiixixi/rune"]
                )
                OCRResultPanelController.shared.show(result: result, on: NSScreen.main)
                DebugAuditSnapshot.captureAfter("16-ocr-result-redesign.png")
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-recording") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                RecordingStatusBarController.shared.show(
                    on: NSScreen.main,
                    auditElapsedSeconds: 83
                )
                DebugAuditSnapshot.captureAfter("18-recording-status-redesign.png")
            }
        } else if let previewAuditArgument = ProcessInfo.processInfo.arguments.first(where: {
            $0 == "--audit-preview" || $0.hasPrefix("--audit-preview-image=")
        }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let url = previewAuditArgument.hasPrefix("--audit-preview-image=")
                    ? URL(fileURLWithPath: String(
                        previewAuditArgument.dropFirst("--audit-preview-image=".count)
                    ))
                    : Bundle.main.url(
                        forResource: "mac-asset-7",
                        withExtension: "png",
                        subdirectory: "Backgrounds/mac"
                    )
                guard let url else { return }
                PreviewOverlay.shared.show(url: url, on: NSScreen.main)
                DebugAuditSnapshot.captureAfter(
                    previewAuditArgument.hasPrefix("--audit-preview-image=")
                        ? "preview-long-image.png"
                        : "17-preview-card-redesign.png"
                )
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-video-preview") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let url = Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                ) else { return }
                PreviewOverlay.shared.show(
                    url: url,
                    on: NSScreen.main,
                    kindOverride: .recording
                )
                DebugAuditSnapshot.captureAfter("22-video-result-redesign.png")
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-video-editor") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let url = URL(fileURLWithPath: "/tmp/rune-video-audit.mp4")
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                VideoEditorWindowController.shared.open(url: url, on: NSScreen.main)
                DebugAuditSnapshot.captureAfter("28-video-editor-progressive-redesign.png")
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-pin") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let url = Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                ) else { return }
                PinnedScreenshotController.shared.pin(
                    url: url,
                    on: NSScreen.main,
                    auditShowsControls: true
                )
                DebugAuditSnapshot.captureAfter("19-pin-redesign.png")
            }
        } else if let settingsArgument = ProcessInfo.processInfo.arguments.first(
            where: { $0.hasPrefix("--audit-settings=") }
        ) {
            let value = String(settingsArgument.dropFirst("--audit-settings=".count))
            let section: SettingsSection? = switch value {
            case "general": .general
            case "capture": .capture
            case "recording": .recording
            case "about": .about
            default: nil
            }
            if value == "history" || value == "videos" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    CaptureLibraryWindowController.shared.open(on: NSScreen.main)
                    DebugAuditSnapshot.captureAfter("library-\(value).png", delay: 1.2)
                }
            } else if let section {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    SettingsWindowController.shared.open(on: NSScreen.main, section: section)
                    DebugAuditSnapshot.captureAfter("settings-\(value).png", delay: 1.2)
                }
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-settings-history") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                CaptureLibraryWindowController.shared.open(on: NSScreen.main)
                DebugAuditSnapshot.captureAfter("21-library-redesign.png")
            }
        } else if let librarySearchArgument = ProcessInfo.processInfo.arguments.first(
            where: { $0.hasPrefix("--audit-library-search=") }
        ) {
            let query = String(
                librarySearchArgument.dropFirst("--audit-library-search=".count)
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                CaptureLibraryWindowController.shared.open(
                    on: NSScreen.main,
                    searchQuery: query
                )
                DebugAuditSnapshot.captureAfter("library-search.png", delay: 1.2)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-library") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                CaptureLibraryWindowController.shared.open(on: NSScreen.main)
                DebugAuditSnapshot.captureAfter("library-redesign.png", delay: 1.2)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                SettingsWindowController.shared.open(on: NSScreen.main)
                DebugAuditSnapshot.captureAfter("settings-redesign-final.png", delay: 1.2)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-confirm-toolbar") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let hosting = NSHostingView(
                    rootView: ConfirmToolbarView(controller: .shared).runeTypography()
                )
                hosting.frame = NSRect(x: 0, y: 0, width: 900, height: 80)
                let fitting = hosting.fittingSize
                let panel = NSPanel(
                    contentRect: NSRect(
                        origin: .zero,
                        size: NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
                    ),
                    styleMask: [.borderless, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.appearance = NSAppearance(named: .darkAqua)
                panel.contentView = hosting
                panel.isReleasedWhenClosed = false
                panel.center()
                panel.makeKeyAndOrderFront(nil)
                self.debugAuditWindow = panel
                DebugAuditSnapshot.captureAfter("confirm-toolbar.png", delay: 0.9)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-freeze-exclusion") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Task { @MainActor in
                    let report = await Self.runFreezeExclusionAudit()
                    try? report.write(
                        to: URL(fileURLWithPath: "/tmp/rune-freeze-exclusion.txt"),
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-quick-copy") {
            // 快速模式端到端：不弹确认台，直接走真实保存链。
            // 验收点是"用户文件夹零写入 + 库内 rendered/ 有成品 + 剪贴板有图"，
            // 所以把三者都写进报告文件供脚本断言。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let imageURL = Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                ), let image = NSImage(contentsOf: imageURL),
                   let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                   let screen = NSScreen.main else { return }

                Task { @MainActor in
                    await CaptureOrchestrator.shared.processQuickCopyAuditFrame(
                        image: cgImage,
                        on: screen
                    )
                    try? Self.quickCopyAuditReport().write(
                        to: URL(fileURLWithPath: "/tmp/rune-quick-copy.txt"),
                        atomically: true,
                        encoding: .utf8
                    )
                    NSApp.terminate(nil)
                }
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-confirm")
                    || ProcessInfo.processInfo.arguments.contains("--audit-confirm-text")
                    || ProcessInfo.processInfo.arguments.contains("--audit-confirm-first-redaction")
                    || ProcessInfo.processInfo.arguments.contains("--audit-confirm-scroll-e2e") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let contentImageArgument = ProcessInfo.processInfo.arguments.first {
                    $0.hasPrefix("--audit-confirm-image=")
                }
                let url = contentImageArgument.map {
                    URL(fileURLWithPath: String($0.dropFirst("--audit-confirm-image=".count)))
                } ?? Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                )
                guard let url, let image = NSImage(contentsOf: url) else { return }
                var rect = NSRect(origin: .zero, size: image.size)
                guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return }
                let targetIsSecondary = ProcessInfo.processInfo.arguments.contains("--audit-secondary")
                guard let screen = targetIsSecondary
                    ? NSScreen.screens.dropFirst().first
                    : NSScreen.main else { return }
                let testsBottomEdge = ProcessInfo.processInfo.arguments.contains("--audit-bottom-edge")
                let localRegion = testsBottomEdge
                    ? CGRect(
                        x: screen.frame.width * 0.25,
                        y: screen.visibleFrame.minY - screen.frame.minY + 12,
                        width: screen.frame.width * 0.50,
                        height: screen.frame.height * 0.30
                    )
                    : CGRect(
                        x: screen.frame.width * 0.18,
                        y: screen.frame.height * 0.21,
                        width: screen.frame.width * 0.64,
                        height: screen.frame.height * 0.58
                    )
                let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
                let globalRegion = CGRect(
                    x: screen.frame.minX + localRegion.minX,
                    y: primaryHeight - (screen.frame.minY + localRegion.maxY),
                    width: localRegion.width,
                    height: localRegion.height
                )
                let crop = CGRect(
                    x: CGFloat(cgImage.width) * 0.18,
                    y: CGFloat(cgImage.height) * 0.21,
                    width: CGFloat(cgImage.width) * 0.64,
                    height: CGFloat(cgImage.height) * 0.58
                ).integral
                let capturedImage: CGImage
                if contentImageArgument != nil {
                    capturedImage = cgImage
                } else {
                    guard let cropped = cgImage.cropping(to: crop) else { return }
                    capturedImage = cropped
                }
                Task {
                    if ProcessInfo.processInfo.arguments.contains("--audit-confirm-scroll-e2e") {
                        let sourceApplication = NSWorkspace.shared.runningApplications.first {
                            $0.bundleIdentifier == "com.google.Chrome"
                        }
                        let source = sourceApplication.map {
                            CaptureSource(
                                bundleIdentifier: $0.bundleIdentifier,
                                applicationName: $0.localizedName ?? "Chrome",
                                windowTitle: nil,
                                processID: $0.processIdentifier
                            )
                        }
                        await CaptureOrchestrator.shared.processScrollTransitionAuditFrame(
                            image: capturedImage,
                            on: screen,
                            region: globalRegion,
                            backgroundImage: cgImage,
                            source: source
                        )
                        DebugAuditSnapshot.captureWindowsCompositeAfter(
                            "scroll-transition-e2e.png",
                            on: screen,
                            background: nil,
                            delay: 0.2
                        )
                        DebugAuditSnapshot.captureWindowLayoutAfter(
                            "scroll-transition-e2e-layout.txt",
                            delay: 0.2
                        )
                        return
                    }
                    _ = await CaptureConfirmController.shared.present(
                        image: capturedImage,
                        on: screen,
                        region: globalRegion,
                        backgroundImage: cgImage
                    )
                    if ProcessInfo.processInfo.arguments.contains("--audit-confirm-transition") {
                        let transition: String
                        if CaptureConfirmController.shared.pendingScrollRequested {
                            transition = "scroll"
                        } else if CaptureConfirmController.shared.pendingBurstRequested {
                            transition = "burst"
                        } else {
                            transition = "none"
                        }
                        try? transition.write(
                            to: URL(fileURLWithPath: "/tmp/rune-confirm-transition.txt"),
                            atomically: true,
                            encoding: .utf8
                        )
                        NSApp.terminate(nil)
                    }
                }
                DebugAuditSnapshot.captureAfter(
                    contentImageArgument != nil
                        ? "39-confirm-content.png"
                        : (targetIsSecondary
                        ? "36-confirm-freeze-secondary.png"
                        : "31-confirm-freeze-redesign.png"),
                    delay: contentImageArgument == nil ? 1.1 : 3.0
                )
                // 先抓小窗，避免全屏窗口的 SCK 截图占住验收队列。
                DebugAuditSnapshot.captureSmallestAfter("confirm-toolbar.png", delay: 0.7)
                DebugAuditSnapshot.captureWindowLayoutAfter(
                    testsBottomEdge
                        ? "38-confirm-layout-bottom-edge.txt"
                        : (targetIsSecondary
                            ? "37-confirm-layout-secondary.txt"
                            : "34-confirm-layout-primary.txt"),
                    delay: 1.1
                )
            }
        } else if let editorAuditArgument = ProcessInfo.processInfo.arguments.first(where: {
            $0 == "--audit-editor" || $0.hasPrefix("--audit-editor-image=")
        }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let url = editorAuditArgument.hasPrefix("--audit-editor-image=")
                    ? URL(fileURLWithPath: String(
                        editorAuditArgument.dropFirst("--audit-editor-image=".count)
                    ))
                    : Bundle.main.url(
                        forResource: "mac-asset-7",
                        withExtension: "png",
                        subdirectory: "Backgrounds/mac"
                    )
                guard let url else { return }
                EditorWindowController.shared.open(url: url, on: NSScreen.main)
                DebugAuditSnapshot.captureAfter(
                    editorAuditArgument.hasPrefix("--audit-editor-image=")
                        ? "editor-long-image.png"
                        : "editor-redesign-final.png",
                    delay: 1.2
                )
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-burst-setup") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let targetScreen = ProcessInfo.processInfo.arguments.contains("--audit-secondary")
                    ? NSScreen.screens.dropFirst().first
                    : NSScreen.main
                BurstSetupPanelController.shared.show(
                    regionSizeText: "1280×720",
                    presetMode: .burst,
                    on: targetScreen,
                    onBegin: { _ in }
                )
                DebugAuditSnapshot.captureAfter("27-burst-setup-icon-redesign.png")
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-burst-live") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                BurstLiveBarController.shared.show(mode: .burst, onStop: {})
                DebugAuditSnapshot.captureAfter("23-burst-live-controls-redesign.png")
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-burst-review") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let source = Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                ) else { return }
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("Rune 连拍验收", isDirectory: true)
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for index in 1...12 {
                    let target = directory.appendingPathComponent(
                        String(format: "连拍_%03d.png", index)
                    )
                    try? FileManager.default.copyItem(at: source, to: target)
                }
                BurstReviewWindowController.shared.show(directory: directory, preselectedCount: 3)
                DebugAuditSnapshot.captureAfter("24-burst-review-selection-redesign.png")
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-scroll") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let screen = NSScreen.main else { return }
                let sampleImage = Bundle.main.url(
                    forResource: "mac-asset-3",
                    withExtension: "jpg",
                    subdirectory: "Backgrounds/mac"
                ).flatMap(NSImage.init(contentsOf:))
                let stitchedPreview = sampleImage.map { image in
                    let repetitions = 4
                    let preview = NSImage(
                        size: NSSize(
                            width: image.size.width,
                            height: image.size.height * CGFloat(repetitions)
                        )
                    )
                    preview.lockFocus()
                    for index in 0..<repetitions {
                        image.draw(
                            in: CGRect(
                                x: 0,
                                y: CGFloat(index) * image.size.height,
                                width: image.size.width,
                                height: image.size.height
                            )
                        )
                    }
                    preview.unlockFocus()
                    return preview
                }
                ScrollCaptureController.shared.prepareAuditState(image: stitchedPreview)

                let target = CGRect(
                    x: screen.frame.midX - min(screen.frame.width * 0.20, 390),
                    y: screen.frame.height - screen.frame.midY - min(screen.frame.height * 0.35, 330),
                    width: min(screen.frame.width * 0.40, 780),
                    height: min(screen.frame.height * 0.70, 660)
                )
                ScrollCaptureStatusBarController.shared.show(on: screen, targetRect: target)
                DebugAuditSnapshot.captureWindowsCompositeAfter(
                    "25-scroll-feishu-flow.png",
                    on: screen,
                    background: sampleImage,
                    delay: 1.1
                )
                DebugAuditSnapshot.captureClosestToSizeAfter(
                    "25-scroll-controls.png",
                    size: CGSize(width: 470, height: 54),
                    delay: 0.8
                )
                DebugAuditSnapshot.captureClosestToSizeAfter(
                    "25-scroll-preview.png",
                    size: CGSize(width: 300, height: 860),
                    delay: 0.9
                )
                DebugAuditSnapshot.captureWindowLayoutAfter("25-scroll-layout.txt", delay: 1.0)
            }
        } else if ProcessInfo.processInfo.arguments.contains("--audit-toast") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                ToastWindow.shared.show(
                    title: "连拍完成",
                    message: "已拍 18 张，可以挑选、删除或导出",
                    systemIcon: "camera.fill",
                    duration: 10
                )
                DebugAuditSnapshot.captureAfter("26-toast-redesign.png")
            }
        }
        #endif

        #if DEBUG
        let automaticUpdateAuditVersion = ProcessInfo.processInfo.arguments.contains(
            "--audit-auto-update-startup"
        ) ? "0.0.1" : nil
        UpdateService.scheduleAutomaticChecks(currentVersionOverride: automaticUpdateAuditVersion)
        #else
        UpdateService.scheduleAutomaticChecks()
        #endif
    }


    func applicationWillTerminate(_ notification: Notification) {
        ShortcutService.shared.unregisterAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }
}
