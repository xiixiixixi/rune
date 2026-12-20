import AppKit
import SwiftUI

struct AnnotationItemView: View {
    let item: AnnotationItem
    let image: NSImage
    let sourceImage: CGImage?
    let originalImageSize: CGSize
    let imageFrame: CGRect
    var canvasFrame: CGRect?
    let isSelected: Bool
    let showsResizeHandles: Bool
    let isEditingText: Bool
    let allowsRedactionPreviewCaching: Bool
    let text: Binding<String>
    let onCommitText: () -> Void
    let onTextSizeChange: (CGSize) -> Void
    /// 图上所有的高亮 / 聚光（含正在拖的那一个）。飞书同款：它们共用一层压暗——
    /// 只有排在最前面的那个负责画压暗，亮区用全部的。不传 = 只有自己一个。
    var spotlightPeers: [AnnotationItem] = []

    private var selectionOutset: CGFloat {
        item.tool == .text ? 0 : 5
    }

    private var spotlightLayerPeers: [AnnotationItem] {
        spotlightPeers.isEmpty ? [item] : spotlightPeers
    }

    /// 画布上 1 个单位等于几个图片像素
    private var unitsPerImagePixel: CGFloat {
        guard originalImageSize.width > 0, imageFrame.width > 0 else { return 1 }
        let scale = imageFrame.width / originalImageSize.width
        return scale.isFinite && scale > 0 ? scale : 1
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if item.tool.isRedactionTool {
                RedactionPreview(
                    image: image,
                    sourceImage: sourceImage,
                    item: item,
                    originalImageSize: originalImageSize,
                    imageFrame: imageFrame,
                    viewBounds: viewBounds,
                    allowsCaching: allowsRedactionPreviewCaching
                )
            } else if item.tool == .spotlight || item.tool == .highlight {
                // 飞书同款：聚光 / 高亮 = 把整张图压暗、挖出一块亮区（聚光挖方框、高亮挖胶囊形，和成品一个画法），
                // 图上所有聚光 / 高亮共用这一层压暗
                SpotlightPreview(
                    opacity: Double(spotlightLayerPeers.map(\.redactionDensity).max() ?? 0),
                    canvasFrame: canvasFrame ?? imageFrame,
                    holes: spotlightLayerPeers.map { peer in
                        let rect = viewRect(peer.bounds)
                        return SpotlightPreview.Hole(
                            rect: rect,
                            capsule: peer.tool == .highlight,
                            radiusCap: AnnotationSpotlightMetrics.capsuleCornerRadiusPoints * 2
                                * peer.annotationPixelsPerPoint * unitsPerImagePixel,
                            minimum: AnnotationSpotlightMetrics.minimumHolePoints
                                * peer.annotationPixelsPerPoint * unitsPerImagePixel
                        )
                    },
                    drawsDim: spotlightLayerPeers.first?.id == item.id
                )
            } else if item.tool.isFilledShape {
                itemPath
                    .fill(fillStyle)
            } else if item.tool == .numberedCircle {
                NumberedCircleAnnotationView(item: item, viewBounds: viewBounds)
            } else if item.tool == .tag {
                TagAnnotationCanvas(item: item, imageFrame: imageFrame, unitsPerImagePixel: unitsPerImagePixel)
            } else if item.tool == .text {
                AnnotationTextItemView(
                    item: item,
                    text: text,
                    viewBounds: viewBounds,
                    imageFrameHeight: imageFrame.height,
                    unitsPerImagePixel: unitsPerImagePixel,
                    isEditing: isEditingText,
                    onCommit: onCommitText,
                    onSizeChange: onTextSizeChange
                )
            } else if item.tool == .watermark {
                TiledWatermarkView(item: item, imageFrame: imageFrame, unitsPerImagePixel: unitsPerImagePixel)
            } else if item.tool == .arrow {
                // 飞书同款：杆和头是一个实心轮廓
                itemPath
                    .fill(item.swatch.color)
            } else {
                itemPath
                    .stroke(item.swatch.color, style: StrokeStyle(lineWidth: item.strokeWidth, lineCap: .round, lineJoin: .round))
            }

            if isSelected {
                selectionOverlay
            }
        }
        .allowsHitTesting(item.tool == .text && isEditingText)
    }

    private var itemPath: Path {
        let rect = viewRect(item.bounds)

        switch item.tool {
        case .select:
            return Path()

        case .rectangle:
            return Path(rect)

        case .filledRectangle:
            return Path(
                roundedRect: rect,
                cornerRadius: AnnotationFilledRectangleMetrics.cornerRadius(for: rect)
            )

        case .pixelate, .blur, .spotlight:
            return Path(rect)

        case .highlight, .watermark:
            return Path(rect)

        case .numberedCircle:
            return Path(ellipseIn: rect)

        case .text:
            return Path()

        case .tag:
            return Path()   // 标签由 TagAnnotationCanvas 整体绘制

        case .ellipse:
            return Path(ellipseIn: rect)

        case .line:
            var path = Path()
            if let start = endpointViewPoints.first,
               let end = endpointViewPoints.last {
                path.move(to: start)
                path.addLine(to: end)
            }
            return path

        case .freehand:
            return freehandPath(points: item.points.map(viewPoint))

        case .arrow:
            guard let start = endpointViewPoints.first,
                  let end = endpointViewPoints.last,
                  let geometry = AnnotationArrowGeometry(start: start, end: end, lineWidth: item.strokeWidth) else {
                return Path()
            }
            return Path(geometry.outline)
        }
    }

    private var fillStyle: Color {
        item.tool.isFilledShape ? item.swatch.color : .clear
    }

    @ViewBuilder
    private var selectionOverlay: some View {
        if !showsResizeHandles {
            SelectionOutlineFrame()
                .frame(
                    width: max(viewBounds.width + selectionOutset * 2, 18),
                    height: max(viewBounds.height + selectionOutset * 2, 18)
                )
                .position(x: viewBounds.midX, y: viewBounds.midY)
        } else if item.tool.usesEndpoints {
            ForEach(endpointViewPoints.indices, id: \.self) { index in
                SelectionHandle()
                    .position(endpointViewPoints[index])
            }
        } else if item.tool == .text {
            TextSelectionFrame()
                .frame(
                    width: max(viewBounds.width, 18),
                    height: max(viewBounds.height, 18)
                )
                .position(x: viewBounds.midX, y: viewBounds.midY)
        } else {
            SelectionFrame()
                .frame(
                    width: max(viewBounds.width + selectionOutset * 2, 18),
                    height: max(viewBounds.height + selectionOutset * 2, 18)
                )
                .position(x: viewBounds.midX, y: viewBounds.midY)
        }

        // P1 像素测量尺：line 工具显示物理像素距离（参考 Shottr 独有能力）
        if item.tool == .line, let start = endpointViewPoints.first, let end = endpointViewPoints.last {
            let scale = originalImageSize.width > 0 && imageFrame.width > 0
                ? originalImageSize.width / imageFrame.width : 1
            let dx = (end.x - start.x) * scale
            let dy = (end.y - start.y) * scale
            let px = Int(hypot(dx, dy))
            if px > 3 {
                let midX = (start.x + end.x) / 2
                let midY = (start.y + end.y) / 2
                Text("\(px) 像素")
                    .font(RuneFont.swiftUI(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
                    .position(x: midX, y: midY - 12)
                    .allowsHitTesting(false)
            }
        }
    }

    private var endpointViewPoints: [CGPoint] {
        guard item.points.count >= 2,
              let first = item.points.first,
              let last = item.points.last else {
            return []
        }

        return [viewPoint(first), viewPoint(last)]
    }

    private var viewBounds: CGRect {
        viewRect(item.bounds)
    }

    private func viewRect(_ rect: CGRect) -> CGRect {
        CGRect(
            x: imageFrame.minX + rect.minX * imageFrame.width,
            y: imageFrame.minY + rect.minY * imageFrame.height,
            width: rect.width * imageFrame.width,
            height: rect.height * imageFrame.height
        )
    }

    private func viewPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: imageFrame.minX + point.x * imageFrame.width,
            y: imageFrame.minY + point.y * imageFrame.height
        )
    }

    /// 飞书同款：拖动收到的点原样连成折线，不做平滑
    private func freehandPath(points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }

        path.move(to: first)
        for point in points.dropFirst() {
            path.addLine(to: point)
        }
        return path
    }
}

private struct NumberedCircleAnnotationView: View {
    let item: AnnotationItem
    let viewBounds: CGRect

    var body: some View {
        let diameter = min(max(viewBounds.width, 1), max(viewBounds.height, 1))

        ZStack {
            Circle()
                .fill(item.swatch.color)
                .overlay {
                    Circle()
                        .stroke(
                            item.swatch.numberedCircleOutlineColor,
                            lineWidth: AnnotationNumberedCircleMetrics.outlineWidth(for: diameter)
                        )
                }

            Text(item.text)
                .font(RuneFont.swiftUI(
                    size: AnnotationNumberedCircleMetrics.fontSize(for: diameter, text: item.text),
                    weight: .bold,
                    design: .rounded
                ))
                .foregroundStyle(item.swatch.numberedCircleTextColor)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .monospacedDigit()
        }
        .frame(width: max(viewBounds.width, 1), height: max(viewBounds.height, 1))
        .position(x: viewBounds.midX, y: viewBounds.midY)
    }
}

private struct AnnotationTextItemView: View {
    let item: AnnotationItem
    let text: Binding<String>
    let viewBounds: CGRect
    let imageFrameHeight: CGFloat
    /// 画布上 1 个图片像素等于几个视图单位
    let unitsPerImagePixel: CGFloat
    let isEditing: Bool
    let onCommit: () -> Void
    let onSizeChange: (CGSize) -> Void

    var body: some View {
        AnnotationTextBoxView(
            text: text,
            font: item.resolvedFont(
                size: fontSize,
                pixelsPerPoint: item.annotationPixelsPerPoint * max(unitsPerImagePixel, 1e-6)
            ),
            chinesePixelSize: fontSize,
            isBold: item.isBold,
            textColor: item.swatch.nsColor,
            shadow: AnnotationTextMetrics.textShadow(for: item.swatch),
            isUnderline: item.isUnderline,
            alignment: item.textAlignment,
            isEditing: isEditing,
            onCommit: onCommit,
            onSizeChange: onSizeChange
        )
        .frame(width: max(viewBounds.width, 1), height: max(viewBounds.height, 1))
        .position(x: viewBounds.midX, y: viewBounds.midY)
    }

    private var fontSize: CGFloat {
        AnnotationTextMetrics.viewFontSize(lineHeight: item.textLineHeight, imageFrameHeight: imageFrameHeight)
    }
}

private struct AnnotationTextBoxView: NSViewRepresentable {
    @Binding var text: String

    let font: NSFont
    /// 飞书同款的中文字号来源：名义字号的像素数（视图单位）向下取整后交给苹方。系统字体的英文字号比它小 2 %，
    /// 所以不能从 font 的字号倒推。
    let chinesePixelSize: CGFloat
    let isBold: Bool
    let textColor: NSColor
    /// 飞书同款：只有黑色、灰色的字带一圈白色柔光，其余颜色没有阴影
    let shadow: NSShadow?
    let isUnderline: Bool
    let alignment: NSTextAlignment
    let isEditing: Bool
    let onCommit: () -> Void
    let onSizeChange: (CGSize) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onCommit: onCommit, onSizeChange: onSizeChange)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = isEditing
        textView.isSelectable = isEditing
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = CGSize(
            width: 1,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.lineBreakMode = .byWordWrapping
        textView.autoresizingMask = [.width, .height]
        textView.insertionPointColor = NSColor.systemBlue
        textView.backgroundColor = .clear
        textView.string = text
        applyStyle(to: textView)

        let scrollView = NSScrollView(frame: .zero)
        scrollView.hasVerticalScroller = isEditing
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = textView
        scrollView.autoresizesSubviews = true

        context.coordinator.textView = textView

        if isEditing {
            Task { @MainActor in
                scrollView.layoutSubtreeIfNeeded()
                self.updateTextViewFrame(textView, in: scrollView)
                self.restyle(textView, coordinator: context.coordinator)
                textView.window?.makeFirstResponder(textView)
                self.reportSize(textView)
            }
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }

        context.coordinator.text = $text
        context.coordinator.onCommit = onCommit
        context.coordinator.onSizeChange = onSizeChange
        context.coordinator.isBold = isBold

        textView.isEditable = isEditing
        textView.isSelectable = isEditing
        scrollView.hasVerticalScroller = isEditing
        updateTextViewFrame(textView, in: scrollView)

        let isNativeEditing = isEditing && textView.window?.firstResponder === textView
        if textView.string != text, !isNativeEditing {
            let selectedRanges = textView.selectedRanges
            textView.string = text
            let length = (textView.string as NSString).length
            textView.selectedRanges = selectedRanges.map { value in
                let range = value.rangeValue
                let location = min(range.location, length)
                let upperBound = min(range.location + range.length, length)
                return NSValue(range: NSRange(location: location, length: upperBound - location))
            }
        }

        restyle(textView, coordinator: context.coordinator)

        if isEditing && textView.window?.firstResponder !== textView {
            Task { @MainActor in
                textView.window?.makeFirstResponder(textView)
            }
        } else if !isEditing && textView.window?.firstResponder === textView {
            Task { @MainActor in
                textView.window?.makeFirstResponder(nil)
            }
        }

        Task { @MainActor in
            // 新宽度完成布局后再测一次，旧窄框产生的换行高度才能及时回落。
            scrollView.layoutSubtreeIfNeeded()
            self.updateTextViewFrame(textView, in: scrollView)
            self.restyle(textView, coordinator: context.coordinator)
            self.reportSize(textView)
        }
    }

    private func reportSize(_ textView: NSTextView) {
        onSizeChange(Self.measuredTextSize(for: textView, isBold: isBold, chinesePixelSize: chinesePixelSize))
    }

    private func updateTextViewFrame(_ textView: NSTextView, in scrollView: NSScrollView) {
        let visibleBounds = scrollView.contentView.bounds
        let size = CGSize(
            width: max(visibleBounds.width, 1),
            height: max(visibleBounds.height, 1)
        )
        if textView.frame.size != size {
            textView.frame = CGRect(origin: .zero, size: size)
        }
        textView.textContainer?.containerSize = CGSize(
            width: size.width,
            height: CGFloat.greatestFiniteMagnitude
        )
    }

    static func measuredTextSize(for textView: NSTextView, isBold: Bool, chinesePixelSize: CGFloat) -> CGSize {
        let font = textView.font ?? NSFont.systemFont(ofSize: AnnotationTextMetrics.minimumFontSize)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let lineCount = CGFloat(AnnotationTextMetrics.lineCount(for: textView.string))
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = textView.alignment
        paragraphStyle.lineBreakMode = .byWordWrapping

        var attributes = textView.typingAttributes
        attributes[.font] = font
        attributes[.paragraphStyle] = paragraphStyle

        let measuredString = textView.string.isEmpty ? " " : textView.string
        // 飞书同款：中文用苹方、字号取整后量宽度——编辑时看到的宽度和换行才和存出来的图一致
        let laidOut = AnnotationTextMetrics.feishuText(
            measuredString,
            font: font,
            bold: isBold,
            attributes: attributes,
            chineseSize: chinesePixelSize
        )
        guard laidOut.hasChinese else {
            return measure(laidOut.attributed, lineUnit: lineHeight, lineCount: lineCount, viewWidth: textView.bounds.width)
        }
        // 含中文时行距固定成主字体的行高（文字框里每一行钉的就是这个高度，成品也是，见 Coordinator）
        let pitch = AnnotationTextMetrics.layoutLineHeight(of: font)
        paragraphStyle.minimumLineHeight = pitch
        paragraphStyle.maximumLineHeight = pitch
        attributes[.paragraphStyle] = paragraphStyle
        let pinned = AnnotationTextMetrics.feishuText(measuredString, font: font, bold: isBold, attributes: attributes, chineseSize: chinesePixelSize).attributed
        return measure(pinned, lineUnit: pitch, lineCount: lineCount, viewWidth: textView.bounds.width)
    }

    private static func measure(_ attributedText: NSAttributedString, lineUnit: CGFloat, lineCount: CGFloat, viewWidth: CGFloat) -> CGSize {
        let naturalRect = attributedText.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        // 宽度按实际内容扩展；靠边放不下时用文字框当前宽度计算换行高度。
        let wrappedRect = attributedText.boundingRect(
            with: CGSize(width: max(viewWidth, 1), height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return CGSize(
            width: ceil(naturalRect.width) + 2,
            height: max(ceil(wrappedRect.height), lineUnit * lineCount)
        )
    }

    /// 排版收尾（要在文字框宽度定下来之后做）：基础样式 → 中文换成苹方 → 行的位置钉到成品的位置
    private func restyle(_ textView: NSTextView, coordinator: Coordinator) {
        coordinator.font = font
        coordinator.chinesePixelSize = chinesePixelSize
        if textView.layoutManager?.delegate !== coordinator {
            textView.layoutManager?.delegate = coordinator
        }
        applyStyle(to: textView)
        applyChineseFonts(to: textView)
        coordinator.pinLines(in: textView)
    }

    private func applyStyle(to textView: NSTextView) {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = alignment
        paragraphStyle.lineBreakMode = .byWordWrapping

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraphStyle
        ]
        if let shadow {
            attributes[.shadow] = shadow
        }
        if isUnderline {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }

        let fontChanged = textView.font != font
        let colorChanged = textView.textColor != textColor
        let alignmentChanged = textView.alignment != alignment
        let wrappingChanged = textView.defaultParagraphStyle?.lineBreakMode != .byWordWrapping

        textView.font = font
        textView.textColor = textColor
        textView.alignment = alignment
        textView.defaultParagraphStyle = paragraphStyle
        textView.typingAttributes = attributes
        textView.textContainer?.lineBreakMode = .byWordWrapping

        guard !textView.string.isEmpty,
              fontChanged || colorChanged || alignmentChanged || wrappingChanged else { return }

        let selectedRanges = textView.selectedRanges
        textView.textStorage?.setAttributes(
            attributes,
            range: NSRange(location: 0, length: (textView.string as NSString).length)
        )
        textView.selectedRanges = selectedRanges
        textView.needsDisplay = true
    }

    /// 飞书同款：中文单独用苹方、字号向下取整（AnnotationTextMetrics.feishuText）。编辑器里的文字框默认只有一种字体，
    /// 不补这一步的话，编辑时看到的中文会比存出来的图宽 3% 左右，换行位置也可能对不上。
    /// 只改字体这一个属性，输入法组字时加的下划线等标记不动；字体已经都对的时候就什么都不碰。
    /// 中文删光了的时候，把之前换成苹方的那几段改回主字体。
    private func applyChineseFonts(to textView: NSTextView) {
        guard let storage = textView.textStorage, !textView.string.isEmpty else { return }
        let laidOut = AnnotationTextMetrics.feishuText(textView.string, font: font, bold: isBold, attributes: [:], chineseSize: chinesePixelSize)
        let whole = NSRange(location: 0, length: laidOut.attributed.length)
        guard laidOut.hasChinese else {
            var location = 0
            while location < whole.length {
                var runRange = NSRange(location: location, length: 0)
                let current = storage.attribute(.font, at: location, longestEffectiveRange: &runRange, in: whole) as? NSFont
                if current != font {
                    storage.addAttribute(.font, value: font, range: runRange)
                    textView.needsDisplay = true
                }
                location = runRange.location + max(runRange.length, 1)
            }
            return
        }
        var location = 0
        while location < whole.length {
            var runRange = NSRange(location: location, length: 0)
            guard let runFont = laidOut.attributed.attribute(.font, at: location, effectiveRange: &runRange) as? NSFont else { break }
            var sameRange = NSRange(location: location, length: 0)
            let current = storage.attribute(.font, at: location, longestEffectiveRange: &sameRange, in: runRange) as? NSFont
            if current != runFont || sameRange.length < runRange.length {
                storage.addAttribute(.font, value: runFont, range: runRange)
                textView.needsDisplay = true
            }
            location = runRange.location + runRange.length
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, NSLayoutManagerDelegate {
        var text: Binding<String>
        var onCommit: () -> Void
        var onSizeChange: (CGSize) -> Void
        var isBold = false
        /// 中文字号的来源（名义字号的像素数，视图单位），见 AnnotationTextBoxView.chinesePixelSize
        var chinesePixelSize: CGFloat = 0
        /// 现在的主字体：行高和基线的规矩按它算
        var font = NSFont.systemFont(ofSize: AnnotationTextMetrics.minimumFontSize)
        /// 文字里有没有中文。有的话文字框每一行都钉到成品的位置（见下面的 layoutManager(_:shouldSetLineFragmentRect:…)）
        private var pinsLines = false
        weak var textView: NSTextView?

        init(text: Binding<String>, onCommit: @escaping () -> Void, onSizeChange: @escaping (CGSize) -> Void) {
            self.text = text
            self.onCommit = onCommit
            self.onSizeChange = onSizeChange
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
            reportSize(textView)
        }

        func textDidEndEditing(_ notification: Notification) {
            onCommit()
        }

        /// 飞书同款：含中文的字，每一行都钉成成品的排法——
        /// 行高 = 主字体一行的高度（系统字体 16.67 / 21.67 / 32 / 48 像素四档是 20 / 26 / 38 / 56），
        /// 基线 = 行顶 + 主字体的上升高度取整（16 / 21 / 31 / 46），和成品 AnnotationDrawing.drawText 是同一个规矩。
        /// 不钉的话，文字框按「这一行里最高的那个字体」放基线：中文（苹方）的上升高度比系统字体大
        /// （16 像素时 16.96 对 16.11，48 像素时 50.88 对 46.4），带中文的行会往下掉 1–5 像素，行距也变松。
        /// 纯西文不钉（返回 false），排法和以前完全一样。
        /// 排版引擎只在主线程上回调这里；这个协议方法本身没标主线程，所以写成 nonisolated、进来再声明「现在就是主线程」。
        nonisolated func layoutManager(
            _ layoutManager: NSLayoutManager,
            shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
            lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
            baselineOffset: UnsafeMutablePointer<CGFloat>,
            in textContainer: NSTextContainer,
            forGlyphRange glyphRange: NSRange
        ) -> Bool {
            // 指针不进主线程那一段：先把现成的值抄出来，算完再写回去
            let proposed = lineFragmentRect.pointee
            let used = lineFragmentUsedRect.pointee
            let pin: (pitch: CGFloat, ascent: CGFloat)? = MainActor.assumeIsolated {
                guard pinsLines else { return nil }
                let pitch = AnnotationTextMetrics.layoutLineHeight(of: font)
                guard pitch > 0 else { return nil }
                return (pitch, AnnotationTextMetrics.layoutAscent(of: font))
            }
            guard let pin else { return false }
            baselineOffset.pointee = pin.ascent
            lineFragmentRect.pointee = CGRect(x: proposed.minX, y: proposed.minY, width: proposed.width, height: pin.pitch)
            lineFragmentUsedRect.pointee = CGRect(x: used.minX, y: used.minY, width: used.width, height: pin.pitch)
            return true
        }

        /// 按「现在这段字有没有中文」决定钉不钉。变了的时候让文字框整段重新排一遍，旧排法才不会留下来。
        func pinLines(in textView: NSTextView) {
            let pins = AnnotationTextMetrics.feishuText(
                textView.string, font: font, bold: isBold, attributes: [:], chineseSize: chinesePixelSize
            ).hasChinese
            guard pins != pinsLines else { return }
            pinsLines = pins
            if let layoutManager = textView.layoutManager {
                layoutManager.invalidateLayout(
                    forCharacterRange: NSRange(location: 0, length: layoutManager.attributedString().length),
                    actualCharacterRange: nil
                )
            }
            textView.needsDisplay = true
        }

        private func reportSize(_ textView: NSTextView) {
            onSizeChange(AnnotationTextBoxView.measuredTextSize(for: textView, isBold: isBold, chinesePixelSize: chinesePixelSize))
        }
    }
}

extension NSCursor {
    nonisolated(unsafe) static let annotationPlus: NSCursor = {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size)
        image.lockFocus()

        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let outline = NSBezierPath()
        outline.move(to: CGPoint(x: center.x - 6, y: center.y))
        outline.line(to: CGPoint(x: center.x + 6, y: center.y))
        outline.move(to: CGPoint(x: center.x, y: center.y - 6))
        outline.line(to: CGPoint(x: center.x, y: center.y + 6))
        NSColor.white.setStroke()
        outline.lineWidth = 5
        outline.lineCapStyle = .round
        outline.stroke()

        let plus = NSBezierPath()
        plus.move(to: CGPoint(x: center.x - 6, y: center.y))
        plus.line(to: CGPoint(x: center.x + 6, y: center.y))
        plus.move(to: CGPoint(x: center.x, y: center.y - 6))
        plus.line(to: CGPoint(x: center.x, y: center.y + 6))
        NSColor.black.setStroke()
        plus.lineWidth = 2
        plus.lineCapStyle = .round
        plus.stroke()

        image.unlockFocus()
        return NSCursor(image: image, hotSpot: center)
    }()
}

private struct RedactionPreview: View {
    let image: NSImage
    let sourceImage: CGImage?
    let item: AnnotationItem
    let originalImageSize: CGSize
    let imageFrame: CGRect
    let viewBounds: CGRect
    let allowsCaching: Bool

    var body: some View {
        if let redactedImage = redactedPreview {
            // 预览图是按原图分辨率算好的，只覆盖「选区 ∩ 图片」那一块（拖出图片边界的部分不处理，和存出来的图一样），
            // 所以画在这块重叠区域上，显示时只是缩放。画到整个选区上的话，拖出图片边界的马赛克在编辑器里会错位、被拉宽。
            let visible = viewBounds.intersection(imageFrame)
            if visible.width > 0, visible.height > 0 {
                Image(nsImage: redactedImage)
                    .interpolation(.medium)
                    .resizable()
                    .frame(width: max(visible.width, 1), height: max(visible.height, 1))
                    .position(x: visible.midX, y: visible.midY)
            }
        }
    }

    private var redactedPreview: NSImage? {
        if let sourceImage {
            return RedactionImageProcessor.previewImageFromCGImage(
                source: sourceImage,
                tool: item.tool,
                density: item.redactionDensity,
                normalizedBounds: item.bounds,
                pixelsPerPoint: item.annotationPixelsPerPoint,
                allowsCaching: allowsCaching
            )
        }
        return RedactionImageProcessor.previewImage(
            source: image,
            tool: item.tool,
            density: item.redactionDensity,
            normalizedBounds: item.bounds,
            originalImageSize: originalImageSize,
            allowsCaching: allowsCaching,
            pixelsPerPoint: item.annotationPixelsPerPoint
        )
    }
}

private struct SelectionFrame: View {
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Rectangle()
                    .stroke(AnnotationSelectionStyle.color, lineWidth: 2)

                SelectionHandle().position(x: 0, y: 0)
                SelectionHandle().position(x: proxy.size.width, y: 0)
                SelectionHandle().position(x: 0, y: proxy.size.height)
                SelectionHandle().position(x: proxy.size.width, y: proxy.size.height)
            }
        }
    }
}

private struct TextSelectionFrame: View {
    var body: some View {
        Rectangle()
            .stroke(AnnotationSelectionStyle.color, lineWidth: 1.5)
    }
}

private struct SelectionOutlineFrame: View {
    var body: some View {
        Rectangle()
            .stroke(AnnotationSelectionStyle.color, lineWidth: 1.5)
    }
}

private struct SelectionHandle: View {
    var body: some View {
        Circle()
            .fill(AnnotationSelectionStyle.color)
            .frame(width: 12, height: 12)
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.18), radius: 2, x: 0, y: 1)
    }
}

private enum AnnotationSelectionStyle {
    static let color = RuneTheme.accent.opacity(0.5)
}

private struct SpotlightPreview: View {
    /// 这一层压暗里的一个亮区（画布坐标）
    struct Hole {
        let rect: CGRect
        let capsule: Bool
        /// 胶囊圆角的最大直径（画布单位）= 32 点
        let radiusCap: CGFloat
        /// 宽或高不到它就不挖洞（画布单位）
        let minimum: CGFloat
    }

    let opacity: Double
    let canvasFrame: CGRect
    let holes: [Hole]
    /// 只有排在最前面的那个高亮负责画压暗，其余的是一张透明视图（选框还要落在它上面）
    let drawsDim: Bool

    var body: some View {
        Canvas { context, size in
            guard drawsDim else { return }
            let overlayRect = CGRect(origin: .zero, size: size)
            var overlayPath = Path(overlayRect)
            // 飞书同款：高亮挖胶囊（圆角 = 宽、高里短的那边的一半，最多 16 点——和成品 AnnotationDrawing 同一个规矩），
            // 聚光挖方框；宽或高不到 9 点就不挖洞，整张图一样暗
            for hole in holes {
                let cutoutRect = CGRect(
                    x: hole.rect.minX - canvasFrame.minX,
                    y: hole.rect.minY - canvasFrame.minY,
                    width: hole.rect.width,
                    height: hole.rect.height
                )
                if cutoutRect.width >= hole.minimum, cutoutRect.height >= hole.minimum {
                    if hole.capsule {
                        let radius = min(cutoutRect.width, cutoutRect.height, hole.radiusCap) / 2
                        overlayPath.addRoundedRect(in: cutoutRect, cornerSize: CGSize(width: radius, height: radius))
                    } else {
                        overlayPath.addRect(cutoutRect)
                    }
                }
            }
            context.fill(overlayPath, with: .color(.black.opacity(opacity)), style: FillStyle(eoFill: true))
        }
        .frame(width: canvasFrame.width, height: canvasFrame.height)
        .position(x: canvasFrame.midX, y: canvasFrame.midY)
        .allowsHitTesting(false)
    }
}

/// 编辑器里的全图水印：直接调 AnnotationDrawing.drawWatermark（和成品同一套排布、字号、角度），
/// 编辑器里看到的就是导出后的样子。
private struct TiledWatermarkView: View {
    let item: AnnotationItem
    let imageFrame: CGRect
    let unitsPerImagePixel: CGFloat

    var body: some View {
        Canvas { context, size in
            guard size.height > 0 else { return }
            // Canvas 给的 CGContext：坐标已经是左上角原点（路径直接画位置就对），但变换矩阵是正的，
            // 所以要告诉 drawWatermark「这本来就是 Y-down」，它才会把字翻成正立（实测：不说明的话字头朝下）
            context.withCGContext { ctx in
                AnnotationDrawing.drawWatermark(
                    item,
                    imageRect: imageFrame,
                    unitsPerImagePixel: unitsPerImagePixel,
                    context: ctx,
                    baseIsTopDown: true
                )
            }
        }
        .allowsHitTesting(false)
    }
}

/// 指向性标注气泡（飞书「标签」同款）：圆点 + 小尾巴 + 深色气泡 + 白色的字。
/// 直接调 AnnotationDrawing.drawTag，和成品同一套几何。
private struct TagAnnotationCanvas: View {
    let item: AnnotationItem
    let imageFrame: CGRect
    let unitsPerImagePixel: CGFloat

    var body: some View {
        Canvas { context, size in
            guard size.height > 0 else { return }
            // 同 TiledWatermarkView：坐标已经是 Y-down、矩阵是正的，要说明 baseIsTopDown 字才正立
            context.withCGContext { ctx in
                AnnotationDrawing.drawTag(
                    item,
                    imageRect: imageFrame,
                    unitsPerImagePixel: unitsPerImagePixel,
                    context: ctx,
                    baseIsTopDown: true
                )
            }
        }
    }
}
