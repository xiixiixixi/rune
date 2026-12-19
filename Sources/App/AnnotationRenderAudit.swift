#if DEBUG
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 标注渲染对照（DEBUG 审计通道）。
///
/// 按一份说明文件把几笔标注画到空白画布上，写出 PNG。不读屏幕、不开窗口、不发鼠标键盘事件；
/// 走的是成品烘焙同一条路径（`AnnotationDrawing.draw(flipped: true)`，和确认台保存 / 复制时一样），
/// 所以出的图就是最终落到图片上的那一层墨迹。用来拿「改之前 → 改之后」的出图，
/// 和飞书在同一张测试图上画的同一笔逐像素比。
///
/// 命令行参数：`--audit-annotation-render=<说明文件>`，报告写到 `/tmp/rune-annotation-render.txt`。
///
/// 说明文件每行一条，`#` 后面是注释：
/// - `size 宽 高`                  出图尺寸（像素）
/// - `out 路径`                    出图路径
/// - `bg 红 绿 蓝`                 可选，底色（0–255）；不写就是透明底
/// - `scale 数`                    可选，图上 1 个像素宽的笔在屏幕上占几个点（默认 1，即 1 倍屏原始尺寸）
/// - `swatch 名`                   可选，之后各笔的颜色（默认 red）
/// - `arrow|line|rect|ellipse|pen 笔宽 x,y x,y …`  一笔标注；坐标是出图上的像素位置，左上角是原点，
///                                  和鼠标按下的位置一致（坐标 400 指第 400 列像素的左边界）
enum AnnotationRenderAudit {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(specPath: String) throws -> String {
        let text = try String(contentsOfFile: specPath, encoding: .utf8)
        var size = CGSize(width: 1080, height: 700)
        var outPath = "/tmp/rune-annotation-render.png"
        var background: CGColor?
        var scale: CGFloat = 1
        var swatch = AnnotationSwatch.red
        var items: [AnnotationItem] = []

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
                size = CGSize(width: width, height: height)

            case "out":
                guard fields.count >= 2 else { throw fail("out 后面要跟路径") }
                outPath = fields[1]

            case "bg":
                guard fields.count >= 4, let red = Double(fields[1]), let green = Double(fields[2]),
                      let blue = Double(fields[3]) else {
                    throw fail("bg 后面要跟红 绿 蓝 三个数")
                }
                background = CGColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)

            case "scale":
                guard fields.count >= 2, let value = Double(fields[1]), value > 0 else {
                    throw fail("scale 后面要跟一个正数")
                }
                scale = value

            case "swatch":
                guard fields.count >= 2, let found = AnnotationSwatch.allCases.first(where: { $0.id == fields[1] }) else {
                    throw fail("没有叫 \(fields.count >= 2 ? fields[1] : "") 的颜色")
                }
                swatch = found

            case "arrow", "line", "rect", "ellipse", "pen":
                guard fields.count >= 2, let width = Double(fields[1]), width > 0 else {
                    throw fail("\(fields[0]) 后面要先写笔宽")
                }
                let points = fields[2...].compactMap { field -> CGPoint? in
                    let parts = field.split(separator: ",").compactMap { Double($0) }
                    guard parts.count == 2 else { return nil }
                    return CGPoint(x: parts[0], y: parts[1])
                }
                guard !points.isEmpty, points.count == fields.count - 2 else {
                    throw fail("\(fields[0]) 后面的坐标要写成 x,y，空格隔开")
                }
                let normalised = points.map { CGPoint(x: $0.x / size.width, y: $0.y / size.height) }
                let xs = normalised.map(\.x)
                let ys = normalised.map(\.y)
                let rect = CGRect(
                    x: xs.min() ?? 0,
                    y: ys.min() ?? 0,
                    width: (xs.max() ?? 0) - (xs.min() ?? 0),
                    height: (ys.max() ?? 0) - (ys.min() ?? 0)
                )
                let tool: AnnotationTool
                switch fields[0] {
                case "arrow": tool = .arrow
                case "line": tool = .line
                case "rect": tool = .rectangle
                case "ellipse": tool = .ellipse
                default: tool = .freehand
                }
                items.append(AnnotationItem(
                    tool: tool,
                    rect: rect,
                    points: normalised,
                    swatch: swatch,
                    strokeWidth: width,
                    strokePixelsPerPoint: scale
                ))

            default:
                throw fail("不认识的指令 \(fields[0])")
            }
        }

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
        if let background {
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
                sourceImage: nil,
                flipped: true,
                minimumTextFontSize: 0.5
            )
            ctx.restoreGState()
        }
        guard let image = ctx.makeImage() else {
            throw Failure(message: "出不了图")
        }
        let url = URL(fileURLWithPath: outPath)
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
            throw Failure(message: "打不开要写的文件 \(outPath)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw Failure(message: "写不出 \(outPath)")
        }
        return "已出图 \(outPath)（\(width)×\(height)，\(items.count) 笔）"
    }
}
#endif
