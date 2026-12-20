#if DEBUG
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// 标注渲染对照（DEBUG 审计通道）。
///
/// 按一份说明文件把几笔标注画到画布上，写出 PNG。不读屏幕、不开窗口、不发鼠标键盘事件。
/// 三条通道：
/// - 渲染对照 `--audit-annotation-render=<说明文件>`：走成品烘焙同一条路径（`AnnotationDrawing.draw(flipped: true)`，
///   和确认台保存 / 复制时一样），出的图就是最终落到图片上的那一层。报告写到 `/tmp/rune-annotation-render.txt`。
/// - 输入对照 `--audit-annotation-input=<说明文件>`：把「鼠标动作」直接喂给真正的确认台画布
///   （`ConfirmCanvasView`，放在一个从不显示的窗口里），再把画布上留下的标注烘焙出图。
///   用来验「鼠标怎么落笔」这一段：坐标取整、Shift、点中已有的图形、太小的笔画、文字和标签的落点。
///   报告写到 `/tmp/rune-annotation-input.txt`。
/// - 编辑器对照 `--audit-annotation-editor=<说明文件>`：把同一批标注交给编辑器里真正用的 SwiftUI 视图
///   （`AnnotationItemView`）离屏画出来，验编辑器那套画法和成品一致（标签、水印在编辑器里是另一套画法）。
///   报告写到 `/tmp/rune-annotation-editor.txt`。
///
/// 说明文件每行一条，`#` 后面是注释。三条通道通用的指令：
/// - `size 宽 高`                  出图尺寸（像素）
/// - `out 路径`                    出图路径
/// - `bg 红 绿 蓝`                 可选，底色（0–255）；不写就是透明底
/// - `source 路径`                 可选，底图（马赛克 / 模糊 / 高亮要有图可处理）
///
/// 渲染对照、编辑器对照的标注指令。坐标是出图上的像素位置，左上角是原点，和鼠标按下的位置一致
/// （坐标 400 指第 400 列像素的左边界）：
/// - `scale 数`                    可选，图上 1 个像素宽的笔在屏幕上占几个点（默认 1，即 1 倍屏原始尺寸）
/// - `swatch 名`                   可选，之后各笔的颜色（默认 red）
/// - `arrow|line|rect|ellipse|pen 笔宽 x,y x,y …`  一笔标注
/// - `mosaic 强度 x1,y1 x2,y2`      马赛克（强度 0–100，对角两个角）
/// - `blur 强度 x1,y1 x2,y2`        模糊
/// - `capsule [不透明度] x1,y1 x2,y2` 高亮（胶囊形；不透明度不写 = 50）
/// - `spot [不透明度] x1,y1 x2,y2`   聚光（方框）
/// - `textsize 档`                 可选，之后 text 和 tag 的字号：写飞书菜单上的数字 12 / 16 / 24 / 36（就是点数；
///                                 1 倍屏成图里名义字号是 16 / 21.33 / 32 / 48 像素）；默认 12 档。
///                                 写别的正数就当「点」用
/// - `text x,y 字…`                文字：x,y 是点击处
/// - `tag x,y 字…`                 标签：x,y 是点击处
/// - `watermark [不透明度] 字…`     水印
///
/// 输入对照的动作指令：
/// - `tool line|rect|ellipse|arrow|pen|filled|text|tag|watermark|mosaic|blur|spotlight|highlight|number`  当前工具
/// - `width 笔宽` / `swatch 名`                   当前粗细、颜色
/// - `drag x1,y1 x2,y2 [步数]`                    按下、拖着走、松开；坐标是鼠标在图上的位置（像素，可带小数）
/// - `sdrag x1,y1 x2,y2 [步数]`                   同上，全程按住 Shift
/// - `path x,y x,y …`                             按下、依次拖过各点、松开
/// - `click x,y` / `dclick x,y`                   点一下 / 双击
/// - `type 字…`                                   往打开着的输入框里写字（先用 text 或 tag 工具 click 一下）
/// - `commit`                                     结束输入（等于切走工具：有字保留，没字丢弃）
/// - `settext 字…`                                改最后一条标注的文字（水印：默认文字里带电脑用户名，审计前换成中性词）
/// - `strength 0–100`                             改最后一条标注的强度（马赛克 / 模糊 / 高亮 / 聚光）
/// - `key 键码`                                   按一个键（51 = 删除）
enum AnnotationRenderAudit {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 说明文件的一行：行号 + 按空格切开的字段（注释已去掉）
    private struct Line {
        let number: Int
        let fields: [String]
    }

    /// 通用设置：出图尺寸、出图路径、底色、底图
    private struct Settings {
        var size = CGSize(width: 1080, height: 700)
        var outPath = ""
        var background: CGColor?
        var source: CGImage?
    }

    // MARK: - 渲染对照

    static func run(specPath: String) throws -> String {
        var settings = Settings()
        var scale: CGFloat = 1
        var swatch = AnnotationSwatch.red
        var textSize = AnnotationTextMetrics.feishuDefaultFontSizePoints
        var items: [AnnotationItem] = []
        for line in try read(specPath, settings: &settings, defaultOutPath: "/tmp/rune-annotation-render.png") {
            if let item = try item(
                from: line,
                size: settings.size,
                scale: &scale,
                swatch: &swatch,
                textSize: &textSize
            ) {
                items.append(item)
            }
        }
        try checkNoPersonalWatermark(items)
        return try bake(
            items,
            size: settings.size,
            background: settings.background,
            baseImage: settings.source,
            outPath: settings.outPath
        )
    }

    /// 编辑器对照：见类型说明。
    @MainActor
    static func runEditor(specPath: String) throws -> String {
        var settings = Settings()
        var scale: CGFloat = 1
        var swatch = AnnotationSwatch.red
        var textSize = AnnotationTextMetrics.feishuDefaultFontSizePoints
        var items: [AnnotationItem] = []
        for line in try read(specPath, settings: &settings, defaultOutPath: "/tmp/rune-annotation-editor.png") {
            if let item = try item(
                from: line,
                size: settings.size,
                scale: &scale,
                swatch: &swatch,
                textSize: &textSize
            ) {
                items.append(item)
            }
        }
        try checkNoPersonalWatermark(items)
        guard let baseImage = settings.source else {
            throw Failure(message: "编辑器对照要先写 source 底图路径")
        }
        let width = Int(settings.size.width.rounded())
        let height = Int(settings.size.height.rounded())
        guard width > 0, height > 0, width <= 20000, height <= 20000 else {
            throw Failure(message: "出图尺寸不对：\(width)×\(height)")
        }
        let image = NSImage(
            cgImage: baseImage,
            size: CGSize(width: CGFloat(baseImage.width), height: CGFloat(baseImage.height))
        )
        let scene = EditorAuditScene(items: items, image: image, sourceImage: baseImage)
            .frame(width: CGFloat(width), height: CGFloat(height))
        // 编辑器里的文字是 AppKit 的文字框（NSViewRepresentable），ImageRenderer 画不了它（只画出一个「禁止」占位），
        // 所以改用和一个从不显示的窗口同样的办法：把画面放进窗口、排好版、直接把视图画成位图。不读屏幕。
        let hosting = NSHostingView(rootView: scene)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: CGSize(width: CGFloat(width), height: CGFloat(height))),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
        hosting.layoutSubtreeIfNeeded()
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw Failure(message: "编辑器视图建不了位图")
        }
        hosting.cacheDisplay(in: bounds, to: bitmap)
        guard let rendered = bitmap.cgImage else {
            throw Failure(message: "编辑器视图画不出图")
        }
        try write(rendered, to: settings.outPath)
        return "已出图 \(settings.outPath)（\(rendered.width)×\(rendered.height)，\(items.count) 笔）"
    }

    /// 编辑器对照用的画面：底图 + 每条标注各一个编辑器里真正的视图（和 EditorCanvasView 里的摆法一样）。
    private struct EditorAuditScene: View {
        let items: [AnnotationItem]
        let image: NSImage
        let sourceImage: CGImage

        var body: some View {
            let imageSize = CGSize(width: CGFloat(sourceImage.width), height: CGFloat(sourceImage.height))
            let imageFrame = CGRect(origin: .zero, size: imageSize)
            ZStack(alignment: .topLeading) {
                Image(nsImage: image)
                    .interpolation(.none)
                ForEach(items) { item in
                    AnnotationItemView(
                        item: item,
                        image: image,
                        sourceImage: sourceImage,
                        originalImageSize: imageSize,
                        imageFrame: imageFrame,
                        canvasFrame: imageFrame,
                        isSelected: false,
                        showsResizeHandles: false,
                        isEditingText: false,
                        allowsRedactionPreviewCaching: false,
                        text: .constant(item.text),
                        onCommitText: {},
                        onTextSizeChange: { _ in },
                        spotlightPeers: items.filter { $0.tool == .highlight || $0.tool == .spotlight }
                    )
                }
            }
        }
    }

    // MARK: - 输入对照

    /// 输入对照：见类型说明。返回一行结果。全程在主线程上做（确认台画布是界面部件，只能主线程碰）。
    @MainActor
    static func runInput(specPath: String) throws -> String {
        var settings = Settings()
        let lines = try read(specPath, settings: &settings, defaultOutPath: "/tmp/rune-annotation-input.png")

        var width = Int(settings.size.width.rounded())
        var height = Int(settings.size.height.rounded())
        guard width > 0, height > 0, width <= 20000, height <= 20000 else {
            throw Failure(message: "出图尺寸不对：\(width)×\(height)")
        }
        // 给了底图就用底图自己的尺寸；没给就铺一层纯色
        let canvasImage = settings.source ?? solidImage(width: width, height: height, colour: settings.background)
        guard let canvasImage else {
            throw Failure(message: "建不了底图")
        }
        width = canvasImage.width
        height = canvasImage.height
        let size = CGSize(width: CGFloat(width), height: CGFloat(height))
        guard let screen = NSScreen.main else {
            throw Failure(message: "找不到屏幕")
        }

        // 画布放进一个从不显示的窗口：鼠标事件的坐标换算走的是和真窗口一样的代码。
        let backingScale = screen.backingScaleFactor
        let viewSize = CGSize(width: CGFloat(width) / backingScale, height: CGFloat(height) / backingScale)
        let canvas = ConfirmCanvasView(
            image: canvasImage,
            backgroundImage: nil,
            capturedRegion: nil,
            screen: screen,
            controller: nil
        )
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: viewSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        canvas.frame = CGRect(origin: .zero, size: viewSize)
        window.contentView = canvas
        defer { window.contentView = nil }

        var tool = AnnotationTool.line
        var strokeWidth: CGFloat = 4
        var swatch = AnnotationSwatch.red
        var eventNumber = 0

        func applyStyle() {
            canvas.selectedTool = tool
            canvas.strokeWidth = strokeWidth
            canvas.selectedSwatch = swatch
        }
        func point(_ field: String, line: Int) throws -> CGPoint {
            let parts = field.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 2 else {
                throw Failure(message: "说明文件第 \(line) 行：坐标要写成 x,y（\(field)）")
            }
            return CGPoint(x: parts[0], y: parts[1])
        }
        func send(_ type: NSEvent.EventType, _ point: CGPoint, shift: Bool, clicks: Int = 1) throws {
            eventNumber += 1
            let location = NSPoint(x: point.x / backingScale, y: viewSize.height - point.y / backingScale)
            guard let event = NSEvent.mouseEvent(
                with: type,
                location: location,
                modifierFlags: shift ? .shift : [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: eventNumber,
                clickCount: clicks,
                pressure: type == .leftMouseUp ? 0 : 1
            ) else {
                throw Failure(message: "造不出鼠标事件")
            }
            switch type {
            case .leftMouseDown: canvas.mouseDown(with: event)
            case .leftMouseDragged: canvas.mouseDragged(with: event)
            default: canvas.mouseUp(with: event)
            }
        }
        func drag(from start: CGPoint, to end: CGPoint, steps: Int, shift: Bool) throws {
            try send(.leftMouseDown, start, shift: shift)
            let count = max(steps, 1)
            for step in 1...count {
                let t = CGFloat(step) / CGFloat(count)
                try send(
                    .leftMouseDragged,
                    CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t),
                    shift: shift
                )
            }
            try send(.leftMouseUp, end, shift: shift)
        }
        func click(at location: CGPoint, clicks: Int) throws {
            try send(.leftMouseDown, location, shift: false, clicks: clicks)
            try send(.leftMouseUp, location, shift: false, clicks: clicks)
        }

        applyStyle()
        for line in lines {
            let fields = line.fields
            func fail(_ message: String) -> Failure {
                Failure(message: "说明文件第 \(line.number) 行：\(message)")
            }
            switch fields[0] {
            case "tool":
                guard fields.count >= 2 else { throw fail("tool 后面要跟工具名") }
                switch fields[1] {
                case "line": tool = .line
                case "rect": tool = .rectangle
                case "ellipse": tool = .ellipse
                case "arrow": tool = .arrow
                case "pen": tool = .freehand
                case "filled": tool = .filledRectangle
                case "text": tool = .text
                case "tag": tool = .tag
                case "watermark": tool = .watermark
                case "mosaic": tool = .pixelate
                case "blur": tool = .blur
                case "spotlight": tool = .spotlight
                case "highlight": tool = .highlight
                case "number": tool = .numberedCircle
                default: throw fail("不认识的工具 \(fields[1])")
                }
                applyStyle()

            case "width":
                guard fields.count >= 2, let value = Double(fields[1]), value > 0 else {
                    throw fail("width 后面要跟一个正数")
                }
                strokeWidth = value
                applyStyle()

            case "swatch":
                guard fields.count >= 2, let found = AnnotationSwatch.allCases.first(where: { $0.id == fields[1] }) else {
                    throw fail("没有叫 \(fields.count >= 2 ? fields[1] : "") 的颜色")
                }
                swatch = found
                applyStyle()

            case "drag", "sdrag":
                guard fields.count >= 3 else { throw fail("\(fields[0]) 后面要跟两个坐标") }
                let start = try point(fields[1], line: line.number)
                let end = try point(fields[2], line: line.number)
                let steps = fields.count >= 4 ? Int(fields[3]) ?? 20 : 20
                try drag(from: start, to: end, steps: steps, shift: fields[0] == "sdrag")

            case "path":
                guard fields.count >= 2 else { throw fail("path 后面要跟坐标") }
                let points = try fields[1...].map { try point($0, line: line.number) }
                try send(.leftMouseDown, points[0], shift: false)
                for point in points.dropFirst() {
                    try send(.leftMouseDragged, point, shift: false)
                }
                try send(.leftMouseUp, points[points.count - 1], shift: false)

            case "click", "dclick":
                guard fields.count >= 2 else { throw fail("\(fields[0]) 后面要跟坐标") }
                try click(at: try point(fields[1], line: line.number), clicks: fields[0] == "dclick" ? 2 : 1)

            case "type":
                guard fields.count >= 2 else { throw fail("type 后面要跟要输入的文字") }
                guard let textView = canvas.subviews
                    .compactMap({ ($0 as? NSScrollView)?.documentView as? NSTextView })
                    .first else {
                    throw fail("现在没有打开的输入框（先用 text 或 tag 工具 click 一下）")
                }
                textView.string = fields[1...].joined(separator: " ")

            case "commit":
                canvas.finishTextEditing()

            case "settext":
                guard !canvas.annotations.isEmpty else { throw fail("settext 前要先画一笔") }
                canvas.annotations[canvas.annotations.count - 1].text = fields.count >= 2
                    ? fields[1...].joined(separator: " ")
                    : ""
                canvas.needsDisplay = true

            case "strength":
                // 改最后一条标注的强度（确认台没有强度滑杆，飞书是靠上一张记住的值；这里直接给数）
                guard fields.count >= 2, let value = Double(fields[1]), value.isFinite else {
                    throw fail("strength 后面要跟 0–100 的数")
                }
                guard let last = canvas.annotations.indices.last else { throw fail("strength 前要先画一笔") }
                canvas.annotations[last].redactionDensity = min(max(value / 100, 0), 1)
                canvas.needsDisplay = true

            case "key":
                guard fields.count >= 2, let keyCode = UInt16(fields[1]),
                      let event = NSEvent.keyEvent(
                        with: .keyDown,
                        location: .zero,
                        modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber,
                        context: nil,
                        characters: "",
                        charactersIgnoringModifiers: "",
                        isARepeat: false,
                        keyCode: keyCode
                      ) else {
                    throw fail("key 后面要跟键码")
                }
                canvas.keyDown(with: event)

            default:
                throw fail("不认识的指令 \(fields[0])")
            }
        }

        let items = canvas.annotations
        try checkNoPersonalWatermark(items)
        if ProcessInfo.processInfo.environment["RUNE_AUDIT_DUMP"] != nil {
            // 排查用：把画布上最终的每一条标注（工具、外框、强度）跟在报告后面
            let dump = items.map { item in
                let r = item.bounds
                return "\(item.tool) x\(r.minX) y\(r.minY) w\(r.width) h\(r.height) d\(item.redactionDensity)"
            }.joined(separator: " | ")
            print("ITEMS(\(items.count)): \(dump)")
        }
        return try bake(
            items,
            size: size,
            background: settings.background,
            baseImage: canvasImage,
            outPath: settings.outPath
        )
    }

    // MARK: - 说明文件

    /// 读说明文件。通用指令（size / out / bg / source）当场处理，其余的行原样返回交给具体的审计。
    private static func read(_ specPath: String, settings: inout Settings, defaultOutPath: String) throws -> [Line] {
        let text = try String(contentsOfFile: specPath, encoding: .utf8)
        var lines: [Line] = []
        for (index, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            let line = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !line.isEmpty else { continue }
            let fields = line.split(separator: " ").map(String.init)
            func fail(_ message: String) -> Failure {
                Failure(message: "说明文件第 \(index + 1) 行：\(message)")
            }
            switch fields[0] {
            case "size":
                guard fields.count >= 3, let width = Double(fields[1]), let height = Double(fields[2]) else {
                    throw fail("size 后面要跟宽和高")
                }
                settings.size = CGSize(width: width, height: height)
            case "out":
                guard fields.count >= 2 else { throw fail("out 后面要跟路径") }
                settings.outPath = fields[1]
            case "bg":
                guard fields.count >= 4, let red = Double(fields[1]), let green = Double(fields[2]),
                      let blue = Double(fields[3]) else {
                    throw fail("bg 后面要跟红 绿 蓝 三个数")
                }
                settings.background = CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
            case "source":
                guard fields.count >= 2 else { throw fail("source 后面要跟底图路径") }
                settings.source = try loadImage(fields[1]) { fail($0) }
            default:
                lines.append(Line(number: index + 1, fields: fields))
            }
        }
        if settings.outPath.isEmpty { settings.outPath = defaultOutPath }
        return lines
    }

    private static func loadImage(_ path: String, fail: (String) -> Failure) throws -> CGImage {
        let url = URL(fileURLWithPath: path)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw fail("读不了底图 \(path)")
        }
        return image
    }

    private static func parsePoints(_ fields: [String], line: Int, what: String) throws -> [CGPoint] {
        var points: [CGPoint] = []
        for field in fields {
            let parts = field.split(separator: ",").compactMap { Double($0) }
            guard parts.count == 2 else {
                throw Failure(message: "说明文件第 \(line) 行：\(what) 的坐标要写成 x,y（\(field)）")
            }
            points.append(CGPoint(x: parts[0], y: parts[1]))
        }
        return points
    }

    /// 一条「标注」指令 → 一个标注。设置类指令（scale / swatch / textsize）改的是传入的设置，返回 nil。
    private static func item(
        from line: Line,
        size: CGSize,
        scale: inout CGFloat,
        swatch: inout AnnotationSwatch,
        textSize: inout CGFloat
    ) throws -> AnnotationItem? {
        let fields = line.fields
        func fail(_ message: String) -> Failure {
            Failure(message: "说明文件第 \(line.number) 行：\(message)")
        }
        func points(_ list: [String]) throws -> [CGPoint] {
            try parsePoints(list, line: line.number, what: fields[0])
        }
        func rect(_ list: [CGPoint]) -> CGRect {
            let xs = list.map(\.x)
            let ys = list.map(\.y)
            return CGRect(
                x: (xs.min() ?? 0) / size.width,
                y: (ys.min() ?? 0) / size.height,
                width: ((xs.max() ?? 0) - (xs.min() ?? 0)) / size.width,
                height: ((ys.max() ?? 0) - (ys.min() ?? 0)) / size.height
            )
        }

        switch fields[0] {
        case "scale":
            guard fields.count >= 2, let value = Double(fields[1]), value > 0 else {
                throw fail("scale 后面要跟一个正数")
            }
            scale = value
            return nil

        case "swatch":
            guard fields.count >= 2, let found = AnnotationSwatch.allCases.first(where: { $0.id == fields[1] }) else {
                throw fail("没有叫 \(fields.count >= 2 ? fields[1] : "") 的颜色")
            }
            swatch = found
            return nil

        case "textsize":
            guard fields.count >= 2, let value = Double(fields[1]), value > 0 else {
                throw fail("textsize 后面要跟字号档（12 / 16 / 24 / 36）或点数")
            }
            // 飞书菜单上的数字换成实测的真实字号（点）
            textSize = AnnotationTextMetrics.feishuFontSizePointsByLabel[Int(value)] ?? value
            return nil

        case "arrow", "line", "rect", "ellipse", "pen":
            guard fields.count >= 2, let width = Double(fields[1]), width > 0 else {
                throw fail("\(fields[0]) 后面要先写笔宽")
            }
            let coordinates = try points(Array(fields.dropFirst(2)))
            let tool: AnnotationTool
            switch fields[0] {
            case "arrow": tool = .arrow
            case "line": tool = .line
            case "rect": tool = .rectangle
            case "ellipse": tool = .ellipse
            default: tool = .freehand
            }
            return AnnotationItem(
                tool: tool,
                rect: rect(coordinates),
                points: coordinates.map { CGPoint(x: $0.x / size.width, y: $0.y / size.height) },
                swatch: swatch,
                strokeWidth: width,
                strokePixelsPerPoint: scale
            )

        case "mosaic", "blur":
            guard fields.count >= 4, let strength = Double(fields[1]), strength >= 0 else {
                throw fail("\(fields[0]) 后面要先写强度（0–100）")
            }
            let coordinates = try points(Array(fields.dropFirst(2)))
            guard coordinates.count == 2 else {
                throw fail("\(fields[0]) 强度后面要跟对角的两个坐标")
            }
            return AnnotationItem(
                tool: fields[0] == "mosaic" ? .pixelate : .blur,
                rect: rect(coordinates),
                points: [],
                swatch: swatch,
                strokeWidth: 4,
                redactionDensity: strength / 100,
                strokePixelsPerPoint: scale
            )

        case "capsule", "spot":
            var rest = Array(fields.dropFirst())
            var opacity = AnnotationSpotlightMetrics.defaultOpacity
            if let head = rest.first, !head.contains(","), let value = Double(head), value >= 0 {
                opacity = min(value / 100, 1)
                rest.removeFirst()
            }
            let coordinates = try points(rest)
            guard coordinates.count == 2 else {
                throw fail("\(fields[0]) 后面要跟对角的两个坐标（前面可以写不透明度 0–100）")
            }
            return AnnotationItem(
                tool: fields[0] == "capsule" ? .highlight : .spotlight,
                rect: rect(coordinates),
                points: [],
                swatch: swatch,
                strokeWidth: 4,
                redactionDensity: opacity,
                strokePixelsPerPoint: scale
            )

        case "text":
            guard fields.count >= 3 else { throw fail("text 后面要跟点击坐标和文字") }
            guard let click = try points([fields[1]]).first else {
                throw fail("text 后面要跟点击坐标和文字")
            }
            // 飞书同款的落点：点击点取整到整像素；第一个字的起笔在它右边 12 点，
            // 基线在它下方 round(1.0625 × 名义字号像素 − 10) 点，行的顶边 = 基线 − 取整后的字体上升高度
            // （苹果把基线画在「顶边 + 上升高度四舍五入」处，所以这里要减取整后的值）。
            // fontPixels 是名义字号的像素数；系统字体的英文在 16 / 24 / 36 档比它小 2 %（见 feishuTextFont）。
            let fontPixels = textSize * 4 / 3 * scale
            let anchor = CGPoint(x: click.x.rounded(.down), y: click.y.rounded(.down))
            let penX = anchor.x + AnnotationTextMetrics.feishuPenOffsetXPoints * scale
            let baseline = anchor.y
                + AnnotationTextMetrics.feishuBaselineOffsetPoints(fontSizePoints: textSize) * scale
            let top = baseline - AnnotationTextMetrics.layoutAscent(
                of: AnnotationTextMetrics.feishuTextFont(nominalPixels: fontPixels, pixelsPerPoint: scale)
            )
            let lineHeight = AnnotationTextMetrics.normalizedLineHeight(
                fontPixelSize: fontPixels,
                imagePixelHeight: size.height
            )
            return AnnotationItem(
                tool: .text,
                rect: CGRect(
                    x: penX / size.width,
                    y: top / size.height,
                    width: min(1, max(0, 1 - penX / size.width)),
                    height: lineHeight * 3
                ),
                points: [],
                swatch: swatch,
                strokeWidth: 4,
                text: fields[2...].joined(separator: " "),
                textLineHeight: lineHeight,
                strokePixelsPerPoint: scale
            )

        case "tag":
            guard fields.count >= 3 else { throw fail("tag 后面要跟点击坐标和文字") }
            guard let click = try points([fields[1]]).first else {
                throw fail("tag 后面要跟点击坐标和文字")
            }
            let anchor = CGPoint(
                x: click.x.rounded(.down) / size.width,
                y: click.y.rounded(.down) / size.height
            )
            let content = fields[2...].joined(separator: " ")
            // 飞书同款：标签的字号跟着文字工具的字号档走
            let fontPixels = textSize * 4 / 3 * scale
            return AnnotationItem(
                tool: .tag,
                rect: AnnotationTagMetrics.defaultRect(
                    anchor: anchor,
                    imageSize: size,
                    text: content,
                    pixelsPerPoint: scale,
                    fontSize: fontPixels
                ),
                points: [anchor],
                swatch: swatch,
                strokeWidth: 4,
                text: content,
                textLineHeight: AnnotationTagMetrics.normalizedLineHeight(
                    imagePixelHeight: size.height,
                    pixelsPerPoint: scale,
                    fontSize: fontPixels
                ),
                strokePixelsPerPoint: scale
            )

        case "watermark":
            guard fields.count >= 2 else { throw fail("watermark 后面要跟文字") }
            var rest = Array(fields.dropFirst())
            var opacity = AnnotationWatermarkMetrics.opacity
            if rest.count >= 2, let value = Double(rest[0]), value >= 0 {
                opacity = min(value / 100, 1)
                rest.removeFirst()
            }
            return AnnotationItem(
                tool: .watermark,
                rect: CGRect(x: 0, y: 0, width: 1, height: 1),
                points: [],
                swatch: swatch,
                strokeWidth: 4,
                redactionDensity: opacity,
                text: rest.joined(separator: " "),
                textLineHeight: AnnotationWatermarkMetrics.normalizedLineHeight(
                    imagePixelHeight: size.height,
                    pixelsPerPoint: scale
                ),
                strokePixelsPerPoint: scale
            )

        default:
            throw fail("不认识的指令 \(fields[0])")
        }
    }

    // MARK: - 出图

    /// 水印的默认文字里有电脑用户名：带着它的图不出，免得带姓名的图留在临时目录里。
    private static func checkNoPersonalWatermark(_ items: [AnnotationItem]) throws {
        let name = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if items.contains(where: { $0.tool == .watermark && $0.text.contains(name) }) {
            throw Failure(message: "水印文字里还是默认的电脑用户名：输入对照先写 settext，渲染对照直接写要用的文字")
        }
    }

    private static func solidImage(width: Int, height: Int, colour: CGColor?) -> CGImage? {
        guard let colourSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colourSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.setFillColor(colour ?? CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// 把标注烘焙到画布并写出 PNG（三条通道共用；和确认台保存 / 复制走同一条路径）。
    private static func bake(
        _ items: [AnnotationItem],
        size: CGSize,
        background: CGColor?,
        baseImage: CGImage?,
        outPath: String
    ) throws -> String {
        let width = Int(size.width.rounded())
        let height = Int(size.height.rounded())
        guard width > 0, height > 0, width <= 20000, height <= 20000 else {
            throw Failure(message: "出图尺寸不对：\(width)×\(height)")
        }
        guard let colourSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colourSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw Failure(message: "建不了画布")
        }
        ctx.setShouldAntialias(true)
        if let baseImage {
            ctx.interpolationQuality = .none
            ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        } else if let background {
            ctx.setFillColor(background)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        if !items.isEmpty {
            // 和确认台烘焙一样：上下文翻成 Y-down 再交给 AnnotationDrawing
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            AnnotationDrawing.draw(
                items,
                in: ctx,
                imageRect: rect,
                fullCanvasRect: rect,
                sourceImage: baseImage,
                flipped: true,
                minimumTextFontSize: 0.5
            )
            ctx.restoreGState()
        }
        guard let image = ctx.makeImage() else {
            throw Failure(message: "出不了图")
        }
        try write(image, to: outPath)
        return "已出图 \(outPath)（\(width)×\(height)，\(items.count) 笔）"
    }

    private static func write(_ image: CGImage, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw Failure(message: "打不开要写的文件 \(path)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw Failure(message: "写不出 \(path)")
        }
    }
}
#endif
