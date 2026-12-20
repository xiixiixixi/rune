import CoreGraphics
import CoreText
import AppKit

enum AnnotationDrawing {

    /// - Parameter previewStrokeScale: 不为 nil 表示这是画到屏幕上的预览（上下文单位是点），
    ///   笔宽 = strokeWidth × 它，不按条目自带的「点 → 图片像素」换算；烘焙到图上时传 nil。
    static func draw(_ items: [AnnotationItem], in ctx: CGContext, imageRect: CGRect, fullCanvasRect: CGRect, sourceImage: CGImage?, flipped: Bool = false, minimumTextFontSize: CGFloat = AnnotationTextMetrics.minimumFontSize, previewStrokeScale: CGFloat? = nil) {
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        let hasRedaction = items.contains { $0.tool.isRedactionTool }
        let canvasSnapshot: CGImage? = hasRedaction ? ctx.makeImage() : nil
        // 上下文里一个单位等于几个图片像素（没给原图就当成 1）
        let unitsPerImagePixel: CGFloat = {
            guard let sourceImage, sourceImage.width > 0, imageRect.width > 0 else { return 1 }
            return imageRect.width / CGFloat(sourceImage.width)
        }()

        // 飞书同款：图上所有高亮 / 聚光共用一层压暗。画到第一个高亮的地方整张图压暗一次，
        // 每个高亮的亮区都从这一层里挖出来（以前是每个高亮各压暗一次，后画的把先画的亮区也盖黑了）
        let spotlightItems = items.filter { $0.tool == .highlight || $0.tool == .spotlight }
        var isSpotlightLayerDrawn = false

        for item in items {
            autoreleasepool {
                ctx.setStrokeColor(item.swatch.nsColor.cgColor)
                ctx.setFillColor(item.swatch.nsColor.cgColor)

                let lineWidth = renderedLineWidth(for: item, imageSize: imageRect.size, previewStrokeScale: previewStrokeScale)
                ctx.setLineWidth(lineWidth)

                switch item.tool {
                case .select:
                    return

                case .rectangle:
                    ctx.stroke(renderedRect(item.bounds, in: imageRect, flipped: flipped))

                case .filledRectangle:
                    let rect = renderedRect(item.bounds, in: imageRect, flipped: flipped)
                    ctx.addPath(CGPath(
                        roundedRect: rect,
                        cornerWidth: AnnotationFilledRectangleMetrics.cornerRadius(for: rect),
                        cornerHeight: AnnotationFilledRectangleMetrics.cornerRadius(for: rect),
                        transform: nil
                    ))
                    ctx.fillPath()

                case .highlight, .spotlight:
                    // 聚光 / 高亮（飞书同款）：整张图压暗，挖出亮区；高亮挖的是胶囊形
                    guard !isSpotlightLayerDrawn else { return }
                    isSpotlightLayerDrawn = true
                    drawSpotlightLayer(
                        spotlightItems,
                        in: imageRect,
                        fullCanvasRect: fullCanvasRect,
                        unitsPerImagePixel: unitsPerImagePixel,
                        flipped: flipped,
                        context: ctx
                    )

                case .ellipse:
                    ctx.strokeEllipse(in: renderedRect(item.bounds, in: imageRect, flipped: flipped))

                case .numberedCircle:
                    drawNumberedCircle(item, in: renderedRect(item.bounds, in: imageRect, flipped: flipped), context: ctx, flipped: flipped)

                case .pixelate, .blur:
                    guard let canvasSnapshot else { return }
                    applyRedaction(
                        item.tool,
                        in: renderedRect(item.bounds, in: imageRect, flipped: flipped),
                        canvasSnapshot: canvasSnapshot,
                        context: ctx,
                        canvasRect: fullCanvasRect,
                        imageRect: imageRect,
                        unitsPerImagePixel: unitsPerImagePixel,
                        density: item.redactionDensity,
                        pixelsPerPoint: item.annotationPixelsPerPoint,
                        flipped: flipped
                    )

                case .text:
                    drawText(item, in: renderedRect(item.bounds, in: imageRect, flipped: flipped), imageHeight: imageRect.height, context: ctx, flipped: flipped, minimumFontSize: minimumTextFontSize, pixelsPerPoint: item.annotationPixelsPerPoint * unitsPerImagePixel)

                case .watermark:
                    withTopDownCoordinates(in: ctx, canvasRect: fullCanvasRect, flipped: flipped) {
                        drawWatermark(item, imageRect: imageRect, unitsPerImagePixel: unitsPerImagePixel, context: ctx)
                    }

                case .tag:
                    withTopDownCoordinates(in: ctx, canvasRect: fullCanvasRect, flipped: flipped) {
                        drawTag(item, imageRect: imageRect, unitsPerImagePixel: unitsPerImagePixel, context: ctx)
                    }

                case .line:
                    guard let first = item.points.first,
                          let last = item.points.last else { return }
                    let start = renderedPoint(first, in: imageRect, flipped: flipped)
                    let end = renderedPoint(last, in: imageRect, flipped: flipped)
                    ctx.beginPath()
                    ctx.move(to: start)
                    ctx.addLine(to: end)
                    ctx.strokePath()

                case .freehand:
                    drawFreehand(points: item.points, imageRect: imageRect, context: ctx, flipped: flipped)

                case .arrow:
                    // 飞书同款：直箭头，杆和头是一个实心轮廓（见 AnnotationArrowMetrics）
                    guard let first = item.points.first,
                          let last = item.points.last,
                          let geometry = AnnotationArrowGeometry(
                            start: renderedPoint(first, in: imageRect, flipped: flipped),
                            end: renderedPoint(last, in: imageRect, flipped: flipped),
                            lineWidth: lineWidth
                          ) else { return }
                    ctx.addPath(geometry.outline)
                    ctx.fillPath()
                }
            }
        }
    }

    static func draw(_ items: [AnnotationItem], in ctx: CGContext, canvasSize: CGSize, sourceImage: CGImage?) {
        let rect = CGRect(origin: .zero, size: canvasSize)
        draw(items, in: ctx, imageRect: rect, fullCanvasRect: rect, sourceImage: sourceImage)
    }

    private static func renderedRect(_ rect: CGRect, in imageRect: CGRect, flipped: Bool = false) -> CGRect {
        if flipped {
            return CGRect(
                x: imageRect.minX + rect.minX * imageRect.width,
                y: imageRect.minY + rect.minY * imageRect.height,
                width: rect.width * imageRect.width,
                height: rect.height * imageRect.height
            )
        }
        return CGRect(
            x: imageRect.minX + rect.minX * imageRect.width,
            y: imageRect.minY + (1 - rect.maxY) * imageRect.height,
            width: rect.width * imageRect.width,
            height: rect.height * imageRect.height
        )
    }

    private static func renderedPoint(_ point: CGPoint, in imageRect: CGRect, flipped: Bool = false) -> CGPoint {
        if flipped {
            return CGPoint(
                x: imageRect.minX + point.x * imageRect.width,
                y: imageRect.minY + point.y * imageRect.height
            )
        }
        return CGPoint(
            x: imageRect.minX + point.x * imageRect.width,
            y: imageRect.minY + (1 - point.y) * imageRect.height
        )
    }

    private static func drawNumberedCircle(_ item: AnnotationItem, in rect: CGRect, context: CGContext, flipped: Bool = false) {
        let diameter = min(rect.width, rect.height)
        guard diameter > 1 else { return }

        let outlineWidth = AnnotationNumberedCircleMetrics.outlineWidth(for: diameter)
        context.saveGState()
        context.setFillColor(item.swatch.nsColor.cgColor)
        context.fillEllipse(in: rect)
        context.setStrokeColor(item.swatch.numberedCircleOutlineNSColor.cgColor)
        context.setLineWidth(outlineWidth)
        context.strokeEllipse(in: rect.insetBy(dx: outlineWidth / 2, dy: outlineWidth / 2))
        context.restoreGState()

        let fontSize = AnnotationNumberedCircleMetrics.fontSize(for: diameter, text: item.text)
        let font = RuneFont.appKit(size: fontSize, weight: .bold)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        paragraphStyle.lineBreakMode = .byClipping

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: item.swatch.numberedCircleTextNSColor,
            .paragraphStyle: paragraphStyle
        ]
        let attributedText = NSAttributedString(string: item.text, attributes: attributes)
        let measuredRect = attributedText.boundingRect(
            with: CGSize(width: rect.width, height: rect.height),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let textRect = CGRect(
            x: rect.minX,
            y: rect.midY - measuredRect.height / 2 - fontSize * 0.04,
            width: rect.width,
            height: measuredRect.height + 2
        )

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: flipped)
        attributedText.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 飞书同款：拖动收到的点原样连成折线（圆头、圆角），不做平滑。
    private static func drawFreehand(points: [CGPoint], imageRect: CGRect, context: CGContext, flipped: Bool = false) {
        guard points.count >= 2 else { return }
        let renderedPoints = points.map { renderedPoint($0, in: imageRect, flipped: flipped) }
        context.beginPath()
        context.addLines(between: renderedPoints)
        context.strokePath()
    }

    /// 所有高亮 / 聚光共用的那一层压暗：整张 canvas 填一次黑色，每个亮区都挖出来。
    /// 几个高亮的不透明度不一样时按最深的那个画——飞书的不透明度滑块是工具级的（一次只能设一个值），
    /// 「同一张图上几个高亮、深浅不同」没取到样，这条是推的。
    private static func drawSpotlightLayer(
        _ items: [AnnotationItem],
        in imageRect: CGRect,
        fullCanvasRect: CGRect,
        unitsPerImagePixel: CGFloat,
        flipped: Bool,
        context ctx: CGContext
    ) {
        let holes = items.compactMap { item in
            AnnotationSpotlightMetrics.holePath(
                for: renderedRect(item.bounds, in: imageRect, flipped: flipped),
                capsule: item.tool == .highlight,
                pixelsPerPoint: item.annotationPixelsPerPoint * unitsPerImagePixel
            )
        }
        let opacity = items.map(\.redactionDensity).max() ?? 0
        AnnotationSpotlightMetrics.drawDim(in: fullCanvasRect, holes: holes, opacity: opacity, context: ctx)
    }

    /// pixelsPerPoint：1 点等于几个当前单位（成品 = 图片上每点几个像素；预览再乘缩放）。飞书同款字体要靠它按「点」取光学字号。
    private static func drawText(_ item: AnnotationItem, in rect: CGRect, imageHeight: CGFloat, context: CGContext, flipped: Bool = false, minimumFontSize: CGFloat = AnnotationTextMetrics.minimumFontSize, pixelsPerPoint: CGFloat = 1) {
        let text = item.text.trimmingCharacters(in: .newlines)
        let minimumExtent: CGFloat = minimumFontSize < 1 ? 0.1 : 1
        guard !text.isEmpty, rect.width > minimumExtent, rect.height > minimumExtent else { return }

        // fontSize 是名义字号的像素数：系统字体在 16 / 24 / 36 档的英文比它小 2 %，中文按它向下取整
        let fontSize = max(item.textLineHeight * imageHeight * AnnotationTextMetrics.fontScale, minimumFontSize)
        let font = item.resolvedFont(size: fontSize, pixelsPerPoint: pixelsPerPoint)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = item.textAlignment
        paragraphStyle.lineBreakMode = .byWordWrapping

        var attributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: item.swatch.nsColor,
            .paragraphStyle: paragraphStyle
        ]
        // 飞书同款：只有黑色、灰色的字带一圈白色柔光
        if let shadow = AnnotationTextMetrics.textShadow(for: item.swatch) {
            attributes[.shadow] = shadow
        }
        if item.isUnderline {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        // 飞书同款：中文单独用苹方、字号 = 名义字号的像素数向下取整；没有中文时 attributes[.font] 就是主字体
        let laidOut = AnnotationTextMetrics.feishuText(text, font: font, bold: item.isBold, attributes: attributes, chineseSize: fontSize)

        NSGraphicsContext.saveGraphicsState()
        // 飞书同款：字可以落在半个像素的位置上（飞书出的图里，字的起笔位置不取整）
        context.saveGState()
        context.setAllowsFontSubpixelPositioning(true)
        context.setAllowsFontSubpixelQuantization(false)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: flipped)
        if laidOut.hasChinese {
            // 含中文的字一行一行画。原因：苹方的上升高度比系统字体大（16 像素时 16.96 对 16.11），
            // 苹果会把带中文的行多往下放 1 像素。飞书的基线只看主字体，所以每行的顶边 =
            // 「飞书定的这一行基线」−「这一行自己的上升高度（取整）」，苹果再往上加回来，基线正好落在飞书的位置。
            let ranges = AnnotationTextMetrics.lineRanges(of: laidOut.attributed, width: rect.width)
            let firstBaseline = rect.minY + AnnotationTextMetrics.layoutAscent(of: font)
            let lineHeight = AnnotationTextMetrics.layoutLineHeight(of: font)
            let wholeText = laidOut.attributed.string as NSString
            for (index, range) in ranges.enumerated() {
                // 行尾的换行符不算这一行
                var end = range.location + range.length
                while end > range.location, Character(UnicodeScalar(wholeText.character(at: end - 1)) ?? " ").isNewline {
                    end -= 1
                }
                guard end > range.location else { continue }
                let line = laidOut.attributed.attributedSubstring(
                    from: NSRange(location: range.location, length: end - range.location)
                )
                guard !line.string.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                let baseline = firstBaseline + CGFloat(index) * lineHeight
                let top = baseline - AnnotationTextMetrics.layoutAscent(of: line)
                line.draw(
                    with: CGRect(x: rect.minX, y: top, width: rect.width, height: max(rect.maxY - top, 0)),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]
                )
            }
        } else {
            laidOut.attributed.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
        context.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: - 标签 / 水印（成品、确认台、编辑器共用）

    /// 画一个标签（飞书同款）。要求当前坐标系是 Y-down（成品 = 图片像素、原点在图左上角；
    /// 编辑器 = 画布坐标）；imageRect 是图在这套坐标里的位置，unitsPerImagePixel 是 1 个图片像素等于几个当前单位。
    static func drawTag(
        _ item: AnnotationItem,
        imageRect: CGRect,
        unitsPerImagePixel: CGFloat,
        context ctx: CGContext,
        baseIsTopDown: Bool = false
    ) {
        guard let anchor = item.points.first else { return }
        let fontSize = max(item.textLineHeight * imageRect.height * AnnotationTextMetrics.fontScale, 9)
        // 标签只有一行：换行当空格
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: "")
        let layout = AnnotationTagMetrics.layout(
            anchor: CGPoint(
                x: imageRect.minX + anchor.x * imageRect.width,
                y: imageRect.minY + anchor.y * imageRect.height
            ),
            text: text,
            fontSize: fontSize,
            pixelsPerPoint: item.annotationPixelsPerPoint * unitsPerImagePixel
        )
        fillTag(
            layout,
            text: text,
            dotColor: item.swatch.nsColor.cgColor,
            pixelsPerPoint: item.annotationPixelsPerPoint * unitsPerImagePixel,
            in: ctx,
            baseIsTopDown: baseIsTopDown
        )
    }

    private static func fillTag(
        _ layout: AnnotationTagMetrics.Layout,
        text: String,
        dotColor: CGColor,
        pixelsPerPoint: CGFloat,
        in ctx: CGContext,
        baseIsTopDown: Bool
    ) {
        // 尾巴和气泡拼成一个整体、一次填色：底色是半透明的，分两次画重叠处会深一块
        let shape = CGMutablePath()
        shape.addPath(layout.tail)
        shape.addRoundedRect(
            in: layout.bubble,
            cornerWidth: AnnotationTagMetrics.bubbleCornerRadiusPoints * pixelsPerPoint,
            cornerHeight: AnnotationTagMetrics.bubbleCornerRadiusPoints * pixelsPerPoint
        )
        ctx.setFillColor(AnnotationTagMetrics.bubbleColor.cgColor)
        ctx.addPath(shape)
        ctx.fillPath()

        // 圆点：8×8、四个角圆 2 点的方块，颜色 = 选中的色点
        let dotRadius = min(
            AnnotationTagMetrics.dotCornerRadiusPoints * pixelsPerPoint,
            layout.dot.width / 2
        )
        ctx.setFillColor(dotColor)
        ctx.addPath(CGPath(
            roundedRect: layout.dot,
            cornerWidth: dotRadius,
            cornerHeight: dotRadius,
            transform: nil
        ))
        ctx.fillPath()

        guard !text.isEmpty else { return }
        // 飞书同款：标签里的中文也用苹方、字号 = 名义字号的像素数向下取整（16 档的「中文」是 21 像素苹方）
        let laidOut = AnnotationTextMetrics.feishuText(text, font: layout.font, bold: false, attributes: [
            .foregroundColor: AnnotationTagMetrics.textColor
        ], chineseSize: layout.chinesePixelSize)
        let line = CTLineCreateWithAttributedString(laidOut.attributed)
        ctx.saveGState()
        // 飞书同款：字可以落在半个像素的位置上
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        // 飞书同款：标签里的字是带「字体平滑」画的，笔画更实。默认档的「WWWW」不开平滑和飞书逐像素比平均差 11.69，开了是 3.62
        ctx.setShouldSmoothFonts(true)
        // 字超出气泡右边的部分裁掉（飞书：气泡顶到图边时也是这样被裁，不往左翻）
        ctx.clip(to: layout.bubble)
        drawLine(line, at: layout.textOrigin, in: ctx, baseIsTopDown: baseIsTopDown)
        ctx.restoreGState()
    }

    /// 全图水印（飞书水印工具同款）：横平竖直的方格，第一格钉在图片左上角，每格里的字向右上方抬 15°。
    /// 坐标要求同 drawTag。
    static func drawWatermark(
        _ item: AnnotationItem,
        imageRect: CGRect,
        unitsPerImagePixel: CGFloat,
        context ctx: CGContext,
        baseIsTopDown: Bool = false
    ) {
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: "")
        guard !text.isEmpty, imageRect.width > 1, imageRect.height > 1 else { return }

        // 飞书的水印字号是固定的（14 像素），不随图片大小变
        let pixelsPerPoint = item.annotationPixelsPerPoint * unitsPerImagePixel
        let fontSize = AnnotationWatermarkMetrics.fontPixelSize(pixelsPerPoint: pixelsPerPoint)
        // 默认用飞书同款的苹方 Medium；用户在编辑器里给水印挑过别的字体就用挑的
        let font = item.fontName.isEmpty && !item.isBold && !item.isItalic
            ? AnnotationWatermarkMetrics.font(size: fontSize)
            : item.resolvedFont(size: fontSize)
        let color = item.swatch.nsColor.withAlphaComponent(min(max(item.redactionDensity, 0), 1))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ]))
        // 飞书的格子按「墨迹宽度」（字实际占的宽，不含两端空白）排
        let inkWidth = CGFloat(CTLineGetImageBounds(line, nil).width)
        guard inkWidth.isFinite, inkWidth > 1, fontSize.isFinite, fontSize > 0 else { return }

        let tile = AnnotationWatermarkMetrics.tile(
            textInkWidth: inkWidth,
            pixelsPerPoint: pixelsPerPoint
        )
        guard tile.pitch.width.isFinite, tile.pitch.height.isFinite,
              tile.pitch.width > 1, tile.pitch.height > 1 else { return }
        let columns = Int(ceil(imageRect.width / tile.pitch.width))
        let rows = Int(ceil(imageRect.height / tile.pitch.height))
        guard columns > 0, rows > 0, columns <= 4096, rows <= 4096 else { return }

        ctx.saveGState()
        // 飞书的基线左端落在 15.25 这样的非整像素位置：允许字按小数像素落点，否则字会被吸到整像素上、和飞书错位
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        ctx.clip(to: [imageRect])
        ctx.translateBy(x: imageRect.minX, y: imageRect.minY)
        for row in 0..<rows {
            for column in 0..<columns {
                ctx.saveGState()
                ctx.translateBy(
                    x: CGFloat(column) * tile.pitch.width + tile.textOrigin.x,
                    y: CGFloat(row) * tile.pitch.height + tile.textOrigin.y
                )
                // Y-down 里负角 = 逆时针 = 文字右端抬高
                ctx.rotate(by: AnnotationWatermarkMetrics.tiltAngle)
                drawLine(line, at: .zero, in: ctx, baseIsTopDown: baseIsTopDown)
                ctx.restoreGState()
            }
        }
        ctx.restoreGState()
    }

    /// 画一行字。坐标系要是整体上下颠倒的（外层做过翻转），这里把字再翻回来保持正立；
    /// 上下文自己的旋转（水印的 15°）照常留着。
    ///
    /// baseIsTopDown：坐标系本来就是 Y-down、但变换矩阵是正的（SwiftUI 的 Canvas 就是这样），
    /// 靠矩阵判断不出来，由调用方直接说明。成品、确认台不传，照旧看矩阵。
    private static func drawLine(_ line: CTLine, at origin: CGPoint, in ctx: CGContext, baseIsTopDown: Bool) {
        ctx.saveGState()
        let transform = ctx.ctm
        let upsideDown = baseIsTopDown || transform.a * transform.d - transform.b * transform.c < 0
        ctx.textMatrix = upsideDown ? CGAffineTransform(scaleX: 1, y: -1) : .identity
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    /// 之后画的东西按 Y-down 坐标理解；上下文本来就是 Y-down（flipped）就什么都不做。
    ///
    /// 只适用于「Y-up 的 CGContext」（成品的位图、确认台的 NSView）。编辑器里 SwiftUI 的 Canvas 不要用：
    /// 它给的 CGContext 变换矩阵是正的、坐标却已经是左上角原点，整体再翻一次会把画的东西翻到画布另一头。
    private static func withTopDownCoordinates(in ctx: CGContext, canvasRect: CGRect, flipped: Bool, _ body: () -> Void) {
        if flipped {
            body()
        } else {
            ctx.saveGState()
            // 只把上下翻过来（绕画布的水平中线翻），横坐标不动
            ctx.translateBy(x: 0, y: canvasRect.minY + canvasRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            body()
            ctx.restoreGState()
        }
    }

    /// 马赛克 / 模糊（飞书同款）：把画布到目前为止的样子（底图 + 已经画上的标注）截一张，
    /// 按飞书的算法处理目标块，再贴回去。算法和确认台、编辑器的预览是同一个（AnnotationRedactionRenderer）。
    private static func applyRedaction(
        _ tool: AnnotationTool,
        in rect: CGRect,
        canvasSnapshot: CGImage,
        context ctx: CGContext,
        canvasRect: CGRect,
        imageRect: CGRect,
        unitsPerImagePixel: CGFloat,
        density: CGFloat,
        pixelsPerPoint: CGFloat,
        flipped: Bool
    ) {
        let targetRect = AnnotationRedactionRenderer.wholePixelRect(rect).intersection(canvasRect)
        guard targetRect.width >= 1, targetRect.height >= 1,
              canvasSnapshot.width > 0, canvasSnapshot.height > 0 else { return }

        // 画布的 1 个单位等于几个快照片素
        let transform = ctx.ctm
        let snapshotPixelsPerUnit = hypot(transform.a, transform.b)
        guard snapshotPixelsPerUnit.isFinite, snapshotPixelsPerUnit > 0 else { return }

        // 一块区域在快照里的位置（快照的 y 从上往下数）
        func snapshotRect(_ region: CGRect) -> CGRect {
            let mapped = region.applying(transform)
            let left = mapped.minX.rounded()
            let bottom = mapped.minY.rounded()
            return CGRect(
                x: left,
                y: CGFloat(canvasSnapshot.height) - mapped.maxY.rounded(),
                width: mapped.maxX.rounded() - left,
                height: mapped.maxY.rounded() - bottom
            )
        }
        let cropRect = snapshotRect(targetRect)
        // 马赛克的格子从图片左上角起排
        let gridOrigin = snapshotRect(imageRect).origin

        guard let output = AnnotationRedactionRenderer.process(
            source: canvasSnapshot,
            tool: tool,
            targetRect: cropRect,
            density: density,
            pixelsPerPoint: pixelsPerPoint * snapshotPixelsPerUnit * unitsPerImagePixel,
            gridOrigin: gridOrigin
        ) else { return }

        ctx.saveGState()
        ctx.clip(to: targetRect)
        ctx.interpolationQuality = .none
        if flipped {
            ctx.translateBy(x: targetRect.minX, y: targetRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(output, in: CGRect(x: 0, y: 0, width: targetRect.width, height: targetRect.height))
        } else {
            ctx.draw(output, in: targetRect)
        }
        ctx.restoreGState()
    }

    private static func renderedLineWidth(for item: AnnotationItem, imageSize: CGSize, previewStrokeScale: CGFloat? = nil) -> CGFloat {
        // 画到屏幕上的预览：上下文单位是点，笔宽就是点数
        if let previewStrokeScale, previewStrokeScale.isFinite, previewStrokeScale > 0 {
            return max(1, item.strokeWidth * previewStrokeScale)
        }
        // 确认台上画的标注：笔宽就是屏幕上的点数，落到图上按「1 点 = 几个图片像素」换算
        // （飞书同款：细 / 中 / 粗 = 4 / 10 / 16，1 倍屏上就是图上的像素数）
        if let pixelsPerPoint = item.strokePixelsPerPoint, pixelsPerPoint.isFinite, pixelsPerPoint > 0 {
            return max(1, item.strokeWidth * pixelsPerPoint)
        }
        // 编辑器里的标注沿用旧算法：按图的长边缩放
        return max(1.5, item.strokeWidth * max(imageSize.width, imageSize.height) / 900)
    }


}
