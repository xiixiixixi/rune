import AppKit
import SwiftUI

enum AnnotationResizeHandle: CaseIterable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case start
    case control
    case end

    static var boxCases: [AnnotationResizeHandle] {
        [.topLeft, .topRight, .bottomLeft, .bottomRight]
    }

    static var endpointCases: [AnnotationResizeHandle] {
        [.start, .end]
    }

    /// 箭头的可拖点只有两端（飞书的箭头是直的，没有弯折点）。
    static var arrowCases: [AnnotationResizeHandle] {
        [.start, .end]
    }

    static func handles(for tool: AnnotationTool) -> [AnnotationResizeHandle] {
        tool == .arrow ? arrowCases : endpointCases
    }

    func corner(in rect: CGRect) -> CGPoint? {
        switch self {
        case .topLeft:
            CGPoint(x: rect.minX, y: rect.minY)
        case .topRight:
            CGPoint(x: rect.maxX, y: rect.minY)
        case .bottomLeft:
            CGPoint(x: rect.minX, y: rect.maxY)
        case .bottomRight:
            CGPoint(x: rect.maxX, y: rect.maxY)
        case .start, .control, .end:
            nil
        }
    }

    func oppositeCorner(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft:
            CGPoint(x: rect.maxX, y: rect.maxY)
        case .topRight:
            CGPoint(x: rect.minX, y: rect.maxY)
        case .bottomLeft:
            CGPoint(x: rect.maxX, y: rect.minY)
        case .bottomRight:
            CGPoint(x: rect.minX, y: rect.minY)
        case .start, .control, .end:
            .zero
        }
    }

    func constrainedPoint(_ point: CGPoint, from anchor: CGPoint, minimumSize: CGFloat) -> CGPoint {
        switch self {
        case .topLeft:
            CGPoint(x: min(point.x, anchor.x - minimumSize), y: min(point.y, anchor.y - minimumSize))
        case .topRight:
            CGPoint(x: max(point.x, anchor.x + minimumSize), y: min(point.y, anchor.y - minimumSize))
        case .bottomLeft:
            CGPoint(x: min(point.x, anchor.x - minimumSize), y: max(point.y, anchor.y + minimumSize))
        case .bottomRight:
            CGPoint(x: max(point.x, anchor.x + minimumSize), y: max(point.y, anchor.y + minimumSize))
        case .start, .control, .end:
            point
        }
    }

    func point(in item: AnnotationItem) -> CGPoint? {
        switch self {
        case .start:
            item.points.first
        case .control:
            item.arrowCurveHandle
        case .end:
            item.points.last
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            nil
        }
    }
}


/// 文字标注的尺寸规则。带「飞书实测」的数字是 2026-12-20 在飞书上用文字工具点出几十段文字，
/// 拿飞书出的图逐像素量出来的。
enum AnnotationTextMetrics {
    static let minimumFontSize: CGFloat = 9
    static let defaultNormalizedLineHeight: CGFloat = 0.06
    /// 默认字体名。空字符串 = 系统字体（飞书用的就是系统字体的常规字重 Regular，它没有字体选项）；
    /// 写别的字体名就是用户在编辑器里自己挑的。
    static let defaultFontName: String = ""
    /// 字体菜单里代表系统字体的那一项
    static let systemFontLabel: String = "系统字体"
    static let fontScale: CGFloat = 0.72
    /// 飞书文字工具的默认字号：菜单上写 12，就是 12 点（1 倍屏 16 像素），图片多大都是这个字号
    static let feishuDefaultFontSizePoints: CGFloat = 12
    /// 飞书字号菜单上的四个数字 = 名义字号（点）。中文和标签按名义字号画（1 倍屏 16 / 21.33 / 32 / 48 像素）；
    /// 文字工具的英文再乘 feishuLatinScale。
    /// 2026-12-20 拿飞书出的图逐像素量的：默认档英文 16 像素 + 光学字号 12，量到的默认档标签气泡宽度全中、
    /// 文字「Hello」逐像素重合；旧结论「12.5 点 / 16.67 像素」是拿自动光学字号的大号字样去比才看出来的，宽了 1 个像素。
    static let feishuFontSizePointsByLabel: [Int: CGFloat] = [12: 12, 16: 16, 24: 24, 36: 36]
    /// 飞书文字的落点（飞书实测，单位是屏幕上的点）：第一个字的起笔在点击处右边 12 点；
    /// 基线（字脚踩的那条线）在点击处下方 round(1.0625 × 名义字号像素 − 10) 点
    /// （16 / 21.33 / 32 / 48 像素 → 7 / 13 / 24 / 41 点，四档都对得上）。
    static let feishuPenOffsetXPoints: CGFloat = 12
    static func feishuBaselineOffsetPoints(fontSizePoints fontSize: CGFloat) -> CGFloat {
        (1.0625 * fontSize * 4 / 3 - 10).rounded()
    }
    /// 飞书文字工具的英文比名义字号小多少：默认的 12 档正好，16 / 24 / 36 档小 2 %
    /// （拿飞书写的「Hello」逐个字母对位置：三档最合的字号是 20.9 / 31.4 / 47.1 像素，名义值 21.33 / 32 / 48 都对不上）。
    /// 标签不乘这个系数（16 档标签里数字每个正好 13 像素宽，就是 21.33 像素的字）。
    static func feishuLatinScale(nominalPoints: CGFloat) -> CGFloat {
        nominalPoints <= 12 ? 1 : 0.98
    }
    /// 飞书同款的西文字体（系统字体）：先按「字号点数」取出字体的描述，再按真正要画的字号实例化。
    /// 苹果的系统字体带「光学字号」：点数越小，用的是笔画越粗、字腔越大的一套字样，描述里的光学字号就等于点数。
    /// 直接拿大字号去取，字样就换成了大字号那一套——默认档的「Hello」用 16.67 像素自动光学字号去比，逐像素平均差 3.31；
    /// 换成「12 点的描述、16 像素」是 1.11。
    static func feishuLatinFont(sizePoints: CGFloat, pixelsPerPoint: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let points = max(1, sizePoints)
        var attributes = NSFont.systemFont(ofSize: points, weight: weight).fontDescriptor.fontAttributes
        attributes[NSFontDescriptor.AttributeName(rawValue: "NSCTFontOpticalSizeAttribute")] = Double(points)
        // 字号按点给：1 点 = 4/3 个 1 倍屏像素，再换成当前单位（2 倍屏的图上 1 点 = 2 个图片像素）
        let size = max(1, points * 4 / 3 * pixelsPerPoint)
        return NSFont(descriptor: NSFontDescriptor(fontAttributes: attributes), size: size)
            ?? NSFont.systemFont(ofSize: size, weight: weight)
    }
    /// 飞书同款系统字体（文字工具、标签共用）。nominalPixels 是名义字号的像素数（当前单位），
    /// pixelsPerPoint 是 1 点等于几个当前单位；latinScale = 文字工具的英文小 2 %（标签传 1）。
    static func feishuFont(
        nominalPixels: CGFloat,
        pixelsPerPoint: CGFloat,
        weight: NSFont.Weight,
        latinScale: CGFloat = 1
    ) -> NSFont {
        let nominalPoints = nominalPixels / (4 / 3 * pixelsPerPoint)
        return feishuLatinFont(sizePoints: nominalPoints * latinScale, pixelsPerPoint: pixelsPerPoint, weight: weight)
    }
    /// 飞书文字工具的西文字体：名义字号（像素数）→ 英文在 16 / 24 / 36 档比名义字号小 2 %
    static func feishuTextFont(nominalPixels: CGFloat, pixelsPerPoint: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        feishuFont(
            nominalPixels: nominalPixels,
            pixelsPerPoint: pixelsPerPoint,
            weight: weight,
            latinScale: feishuLatinScale(nominalPoints: nominalPixels / (4 / 3 * pixelsPerPoint))
        )
    }
    /// 飞书同款的中文字号：名义字号的像素数向下取整（默认档 16，16 / 24 / 36 档 21 / 32 / 48）。
    /// 加一个很小的数再取整：24 档算出来是 31.99999，直接取整会掉到 31。
    static func feishuChinesePixelSize(nominalPixels: CGFloat) -> CGFloat {
        (nominalPixels + 0.0001).rounded(.down)
    }
    /// 飞书文字默认不带阴影；只有黑色、灰色的字外面有一圈很淡的白色柔光，保证压在深色画面上也看得清
    static func glowColor(for swatch: AnnotationSwatch) -> NSColor? {
        switch swatch.id {
        case AnnotationSwatch.black.id, AnnotationSwatch.grey.id: NSColor.white.withAlphaComponent(0.9)
        default: nil
        }
    }
    static var textGlow: NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.white.withAlphaComponent(0.9)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = .zero
        return shadow
    }

    /// 编辑器里新建文字的默认字号（编辑器有自己的字号控件；这是它的初始值）
    static func defaultCaptureFontSize(imagePixelWidth: CGFloat) -> CGFloat {
        guard imagePixelWidth.isFinite else { return 18 }
        return min(max((imagePixelWidth * 0.015).rounded(), 18), 44)
    }

    /// 飞书默认字号换算成图片像素：16 像素 × 每点几个像素
    static func feishuDefaultFontPixelSize(pixelsPerPoint: CGFloat) -> CGFloat {
        feishuDefaultFontSizePoints * 4 / 3 * pixelsPerPoint
    }

    static func normalizedLineHeight(fontPixelSize: CGFloat, imagePixelHeight: CGFloat) -> CGFloat {
        guard fontPixelSize.isFinite, fontPixelSize > 0,
              imagePixelHeight.isFinite, imagePixelHeight > 0 else {
            return defaultNormalizedLineHeight
        }
        return fontPixelSize / (imagePixelHeight * fontScale)
    }

    /// 文字的阴影：飞书只有黑色、灰色的字带一圈白色柔光，其余颜色不带
    static func textShadow(for swatch: AnnotationSwatch) -> NSShadow? {
        AnnotationTextMetrics.glowColor(for: swatch) == nil ? nil : AnnotationTextMetrics.textGlow
    }

    static func fontDisplayName(_ name: String) -> String {
        name.isEmpty ? systemFontLabel : name
    }

    static func viewFontSize(lineHeight: CGFloat, imageFrameHeight: CGFloat) -> CGFloat {
        max(lineHeight * imageFrameHeight * fontScale, minimumFontSize)
    }

    static func renderedFontSize(lineHeight: CGFloat, imagePixelHeight: CGFloat) -> CGFloat {
        max(lineHeight * imagePixelHeight * fontScale, minimumFontSize)
    }

    /// 排字用的上升高度（取整后的）。苹果画一段字时，把第一行字的基线放在「文字框顶边 + 上升高度四舍五入」处
    /// （16.11 → 16、20.95 → 21、30.94 → 31、46.4 → 46）。所以反过来由基线推文字框顶边时，要减取整后的上升高度，
    /// 基线才正好落在飞书的位置上（实测 16.67 / 21.67 / 32 / 48 像素四档：不取整时差 −0.11 / +0.06 / +0.06 / −0.4 像素）。
    static func layoutAscent(of font: NSFont) -> CGFloat {
        font.ascender.rounded()
    }

    static func lineCount(for text: String) -> Int {
        let lines = text.components(separatedBy: .newlines)
        return max(lines.count, 1)
    }

    static func minimumNormalizedWidth(lineHeight: CGFloat, imageSize: CGSize) -> CGFloat {
        guard imageSize.width > 0, imageSize.height > 0 else { return 0.02 }
        let fontSize = renderedFontSize(lineHeight: lineHeight, imagePixelHeight: imageSize.height)
        return max(0.02, (fontSize * 0.5 + 4) / imageSize.width)
    }

    static func resolvedFont(name: String, size: CGFloat, bold: Bool, italic: Bool) -> NSFont {
        var descriptor: NSFontDescriptor
        var traits: NSFontDescriptor.SymbolicTraits = []
        if !name.isEmpty,
           let family = NSFontManager.shared.availableMembers(ofFontFamily: name), !family.isEmpty {
            descriptor = NSFontDescriptor(fontAttributes: [.family: name]).withSize(size)
            if bold { traits.insert(.bold) }
        } else {
            // 系统字体（飞书同款）：不加粗 = Regular 字重，加粗 = Bold。
            // 中文不在这里挂后备字体：画成品时由 feishuText 把中文单独挑出来、用苹方按取整后的字号画（见下）
            descriptor = NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular).fontDescriptor
        }

        if italic {
            traits.insert(.italic)
        }
        if !traits.isEmpty {
            descriptor = descriptor.withSymbolicTraits(traits)
        }

        return NSFont(descriptor: descriptor, size: size) ?? NSFont.systemFont(ofSize: size)
    }

    // MARK: 飞书同款排字：中文单独用苹方、字号向下取整

    /// 排好的整段字，以及里面有没有中文
    struct LaidOutText {
        let attributed: NSAttributedString
        let hasChinese: Bool
    }

    /// 飞书同款：一段字里「主字体画不了、苹方画得了」的字符（中文）单独成段，用「苹方-简」画，
    /// 字号 = 名义字号的像素数向下取整（飞书出图逐像素量出来的：默认档中文 16 像素、16 档 21、24 档 32、36 档 48；
    /// 英文不取整：标签 16 / 21.33 / 32 / 48，文字工具 16 / 20.9 / 31.4 / 47，四个字「中文测试」两边都是 64 像素宽）。
    /// chineseSize 就是这个名义字号的像素数；不传 = 用主字号的像素数向下取整（主字体不是飞书同款系统字体时才这么用）。
    /// 别的属性原样带上。系统里找不到苹方时整段照旧用主字体画。
    static func feishuText(
        _ text: String,
        font baseFont: NSFont,
        bold: Bool,
        attributes: [NSAttributedString.Key: Any],
        chineseSize: CGFloat? = nil
    ) -> LaidOutText {
        var baseAttributes = attributes
        baseAttributes[.font] = baseFont
        let resolvedChineseSize = feishuChinesePixelSize(nominalPixels: chineseSize ?? baseFont.pointSize)
        guard resolvedChineseSize >= 1,
              let chinese = AnnotationFixedFont.chineseFont(size: resolvedChineseSize, bold: bold) else {
            return LaidOutText(attributed: NSAttributedString(string: text, attributes: baseAttributes), hasChinese: false)
        }

        var chineseAttributes = baseAttributes
        chineseAttributes[.font] = chinese

        let scalars = text.unicodeScalars
        let output = NSMutableAttributedString()
        var runStart = scalars.startIndex
        var runIsChinese = false
        var hasChinese = false

        func closeRun(_ end: String.UnicodeScalarView.Index) {
            guard end > runStart else { return }
            output.append(NSAttributedString(
                string: String(scalars[runStart..<end]),
                attributes: runIsChinese ? chineseAttributes : baseAttributes
            ))
        }

        var cursor = scalars.startIndex
        for scalar in scalars {
            // 组合符号、零宽符跟着前一个字走，不单独成段
            let attachesToPrevious = scalar.properties.isDefaultIgnorableCodePoint
                || scalar.properties.canonicalCombiningClass != .notReordered
            let isChinese = attachesToPrevious && cursor > scalars.startIndex
                ? runIsChinese
                : !renders(scalar, in: baseFont) && renders(scalar, in: chinese)
            if isChinese != runIsChinese {
                closeRun(cursor)
                runStart = cursor
                runIsChinese = isChinese
            }
            hasChinese = hasChinese || isChinese
            cursor = scalars.index(after: cursor)
        }
        closeRun(cursor)

        guard hasChinese else {
            return LaidOutText(attributed: NSAttributedString(string: text, attributes: baseAttributes), hasChinese: false)
        }
        return LaidOutText(attributed: output, hasChinese: true)
    }

    /// 这个字体能不能自己画出这个字符（画不了 = 会被换成别的字体）
    private static func renders(_ scalar: Unicode.Scalar, in font: NSFont) -> Bool {
        var characters = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        guard CTFontGetGlyphsForCharacters(font as CTFont, &characters, &glyphs, characters.count) else { return false }
        return !glyphs.contains(0)
    }

    /// 一段字按宽度 width 折行以后，每一行在原串里的范围（用的就是苹果文字框那一套断行）
    static func lineRanges(of text: NSAttributedString, width: CGFloat) -> [NSRange] {
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        let path = CGPath(
            rect: CGRect(x: 0, y: 0, width: max(width, 1), height: 1_000_000),
            transform: nil
        )
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        guard let lines = CTFrameGetLines(frame) as? [CTLine] else { return [] }
        return lines.map { line in
            let range = CTLineGetStringRange(line)
            return NSRange(location: range.location, length: range.length)
        }
    }

    /// 一行字里最高的上升高度（取整后）。一行里混着两种字体时，苹果按最高的那个放基线。
    static func layoutAscent(of text: NSAttributedString) -> CGFloat {
        var ascent: CGFloat = 0
        var location = 0
        while location < text.length {
            var range = NSRange(location: location, length: 0)
            if let font = text.attribute(.font, at: location, effectiveRange: &range) as? NSFont {
                ascent = max(ascent, layoutAscent(of: font))
            }
            location = range.location + max(range.length, 1)
        }
        return ascent
    }

    /// 主字体一行的高度（苹果的算法：上升高度四舍五入 + 下降高度四舍五入 + 行间距；
    /// 实测系统字体 16.67 / 21.67 / 32 / 48 像素四档是 20 / 26 / 38 / 56）
    static func layoutLineHeight(of font: NSFont) -> CGFloat {
        font.ascender.rounded() + (-font.descender).rounded() + font.leading
    }
}

/// 飞书同款：系统字体固定字重（标签气泡和水印里的字固定用它，不跟随文字标注的字体设置）
enum AnnotationFixedFont {
    /// 飞书同款：系统字体里没有的字（中文）交给「苹方-简」画，不加粗用常规体、加粗用中粗体。
    /// 系统里找不到这个字体时返回 nil。
    static func chineseFont(size: CGFloat, bold: Bool) -> NSFont? {
        NSFont(name: bold ? "PingFangSC-Semibold" : "PingFangSC-Regular", size: max(1, size))
    }

    /// 常规字重（Regular）：飞书文字、标签里的字是它
    static func regular(size: CGFloat) -> NSFont {
        NSFont.systemFont(ofSize: max(1, size), weight: .regular)
    }

    /// Medium 字重：飞书水印里的字是它
    static func medium(size: CGFloat) -> NSFont {
        NSFont.systemFont(ofSize: max(1, size), weight: .medium)
    }
}

enum AnnotationNumberedCircleMetrics {
    static let normalizedDiameter: CGFloat = 0.039

    static func defaultRect(
        centeredAt point: CGPoint,
        imageSize: CGSize,
        within allowedBounds: CGRect
    ) -> CGRect {
        let height = normalizedDiameter
        let width = imageSize.width > 0
            ? height * max(imageSize.height, 1) / imageSize.width
            : height
        let maxX = max(allowedBounds.minX, allowedBounds.maxX - width)
        let maxY = max(allowedBounds.minY, allowedBounds.maxY - height)

        return CGRect(
            x: min(max(point.x - width / 2, allowedBounds.minX), maxX),
            y: min(max(point.y - height / 2, allowedBounds.minY), maxY),
            width: width,
            height: height
        )
    }

    static func fontSize(for diameter: CGFloat, text: String) -> CGFloat {
        let digitCount = max(text.count, 1)
        let scale: CGFloat
        if digitCount <= 2 {
            scale = 0.54
        } else if digitCount == 3 {
            scale = 0.44
        } else {
            scale = 0.34
        }

        return max(8, diameter * scale)
    }

    static func outlineWidth(for diameter: CGFloat) -> CGFloat {
        max(1, diameter * 0.055)
    }
}

enum AnnotationFilledRectangleMetrics {
    static func cornerRadius(for rect: CGRect) -> CGFloat {
        min(12, max(3, min(rect.width, rect.height) * 0.08))
    }
}


/// 聚光 / 高亮（飞书同款）：把整张图压暗，挖出一块亮区。
/// - 聚光：方形亮区
/// - 高亮：胶囊形亮区（圆角 = 高的一半，最大 16 点；飞书出图逐行量的：20 / 30 / 45 / 60 / 80 / 100 / 150 / 200 像素高的胶囊，
///   圆角分别是 10 / 15 / 16 / 16 / 16 / 16 / 16 / 16），就是飞书高亮工具默认的「胶囊」样式
/// 压暗不透明度默认 50 %（飞书滑杆的默认档）。亮区的宽或高不到 9 点时不挖洞，整张图一样暗（飞书实测）。
/// 图上所有聚光 / 高亮共用一层压暗：整张图只压暗一次，每个亮区都从这一层里挖出来
/// （飞书出图实测：一张图上 13 个胶囊，13 个亮区全是原图亮度，其余纯黑）。
enum AnnotationSpotlightMetrics {
    static let defaultOpacity: CGFloat = 0.5
    /// 高亮胶囊的圆角上限（点）
    static let capsuleCornerRadiusPoints: CGFloat = 16
    /// 亮区最小尺寸（点）；比它小就不挖洞
    static let minimumHolePoints: CGFloat = 9

    /// 亮区的形状；返回 nil 表示太小、不挖洞。
    static func holePath(for rect: CGRect, capsule: Bool, pixelsPerPoint: CGFloat) -> CGPath? {
        let minimum = minimumHolePoints * pixelsPerPoint
        guard rect.width >= minimum, rect.height >= minimum else { return nil }
        guard capsule else { return CGPath(rect: rect, transform: nil) }
        let radius = min(rect.width, rect.height, capsuleCornerRadiusPoints * 2 * pixelsPerPoint) / 2
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// 一层压暗里的所有亮区合成一个轮廓（互相重叠的亮区并成一块，重叠处不会又变暗）。
    /// 只有一个亮区时原样返回。
    static func unionHoles(_ holes: [CGPath]) -> CGPath? {
        guard var union = holes.first else { return nil }
        for hole in holes.dropFirst() {
            union = union.union(hole)
        }
        return union
    }

    /// 画一层压暗：整块 canvas 填黑色（不透明度 opacity），挖掉 holes 里的每一块亮区。
    static func drawDim(in canvas: CGRect, holes: [CGPath], opacity: CGFloat, context ctx: CGContext) {
        guard opacity > 0 else { return }
        ctx.saveGState()
        ctx.setFillColor(CGColor(gray: 0, alpha: min(max(opacity, 0), 1)))
        if let hole = unionHoles(holes) {
            let path = CGMutablePath()
            path.addRect(canvas)
            path.addPath(hole)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.fill(canvas)
        }
        ctx.restoreGState()
    }
}

/// 马赛克 / 模糊 / 高亮 / 聚光的强度换算（飞书实测）：
/// - 马赛克的块边长 = 4.5 + 0.3 × 百分比（点），四舍五入到整点：0 % → 5，25 % → 12，50 % → 20，75 % → 27，
///   99 % → 34，100 % → 35（飞书框选马赛克拖到头是 100 %、块边长 35；手涂的滑杆读数到头是 99）
/// - 模糊的高斯 σ = 4.5 + 0.30 × 百分比（点）：0 % → 4.5，25 % → 12，50 % → 19.5，100 % → 34.5
/// 强度 0 % 不是「不处理」，而是最小的块 / 最轻的模糊。
enum AnnotationRedactionStrength {
    static func percent(_ density: CGFloat) -> CGFloat {
        min(max(density.isFinite ? density : 0, 0), 1) * 100
    }

    static func mosaicBlockSize(density: CGFloat, pixelsPerPoint: CGFloat) -> CGFloat {
        (4.5 + 0.3 * percent(density)).rounded() * pixelsPerPoint
    }

    static func blurSigma(density: CGFloat, pixelsPerPoint: CGFloat) -> CGFloat {
        (4.5 + 0.30 * percent(density)) * pixelsPerPoint
    }

    /// 新建一条标注时的强度。飞书第一次用是 50 %（马赛克、模糊、高亮都是，2026-12-19 第一次打开时滑杆读数 50 %），
    /// 之后记住上一次用过的值（下一次打开截图，滑杆还停在上次的位置）。这里也一样：
    /// 上次用过的值存在偏好设置里，没存过就用 50 %。
    static func defaultDensity(for tool: AnnotationTool) -> CGFloat {
        let factory: CGFloat
        switch tool {
        case .pixelate, .blur, .spotlight, .highlight: factory = 0.5
        case .watermark: factory = AnnotationWatermarkMetrics.opacity
        default: factory = 0.55
        }
        if let stored = UserDefaults.standard.object(forKey: defaultsKey(for: tool)) as? Double, stored.isFinite {
            return min(max(CGFloat(stored), 0), 1)
        }
        return factory
    }

    /// 用户调过强度之后记下来（马赛克和模糊共用一个值，飞书上它们是同一根滑杆）
    static func rememberDensity(_ density: CGFloat, for tool: AnnotationTool) {
        let value = Double(percent(density) / 100)
        UserDefaults.standard.set(value, forKey: defaultsKey(for: tool))
    }

    private static func defaultsKey(for tool: AnnotationTool) -> String {
        switch tool {
        case .pixelate, .blur: "annotationStrength.mosaicBlur"
        case .spotlight: "annotationStrength.spotlight"
        case .highlight: "annotationStrength.highlight"
        case .watermark: "annotationStrength.watermark"
        default: "annotationStrength.\(tool.rawValue)"
        }
    }
}

/// 指向性标注气泡（飞书「标签」同款）。尺寸是 2026-12-20 拿飞书出的图逐像素量的，单位是屏幕上的点；
/// 点击处记作锚点 (ax, ay)：
/// - 圆点：直径 8.2 的圆，圆心在 (ax+14, ay−1)，颜色 = 选中的色点
/// - 三角尖：尖朝左的三角形，尖端在 (ax+20, ay−1)，底边贴着气泡左沿、从 ay−8 到 ay+6，和字号无关
/// - 气泡：左上角 (ax+28, ay−24)，高 47（字号 16 / 24 档是 55 / 69），宽 = max(70, 文字宽度四舍五入 + 30)，
///   圆角 5，底色 (49,53,65) 不透明度 88 %，没有描边；右边出界就直接被图边裁掉，不翻到左边
///   （默认字号下量到的 34 个气泡宽度全部对得上；16 / 24 档还差 1–3 点：飞书那两档的字母比系统字体任何一档都窄
///   1.5–5 %，数字却和名义字号一样宽，而且自身前后不一致——同样一串 i，6 个折合每个 7 点、13 个折合 6.77 点）
/// - 文字：白色系统字体 Regular 字重，开着字体平滑，字号跟着文字工具的字号档（默认 16 像素 = 12 点），光学字号跟着点数走
///   （和文字工具不同：16 / 24 档的标签里英文不缩小，16 档标签里数字每个正好 13 像素宽）；中文用苹方 Regular，字号 = 名义像素向下取整；
///   起笔在 (气泡左边 + 12)，基线 = 气泡顶边 + ⌊(气泡高 − 上升高度 − 下降高度) / 2 + 上升高度⌋
///   （上升、下降高度用字体原始小数），也就是文字在气泡里竖直居中：默认字号基线在 ay+5，16 档 ay+11，24 档 ay+22
enum AnnotationTagMetrics {
    struct Layout {
        let anchor: CGPoint
        let fontSize: CGFloat
        let textAdvance: CGFloat
        /// 气泡里的字用的字体（和 anchor、fontSize 同一单位）
        let font: NSFont
        /// 气泡里中文的字号（同一单位）：名义字号的像素数向下取整
        let chinesePixelSize: CGFloat
        /// 圆点
        let dot: CGRect
        /// 三角尖
        let tail: CGPath
        /// 气泡
        let bubble: CGRect
        /// 文字的起笔点（基线左端）
        let textOrigin: CGPoint

        /// 圆点 + 三角尖 + 气泡的外框
        var bounds: CGRect {
            bubble.union(dot).union(tail.boundingBox)
        }
    }

    /// 圆点：直径 8.2，圆心在 (ax+14, ay−1)。飞书实测（fs-c-tagCol2 的蓝色圆点，拿圆去逐像素对）：半径 4.1 最吻合，
    /// 各行宽度 4.02 / 6.63 / 7.57 / 7.88 / 7.88 / 7.57 / 6.63 / 4.02；半径 4.0 的话最外两行只有 3.57，窄了小半点
    static let dotSidePoints: CGFloat = 8.2
    /// 圆点的圆角 = 边长的一半，也就是正圆
    static let dotCornerRadiusPoints: CGFloat = 4.1
    static let dotOffsetPoints = CGPoint(x: 9.9, y: -5.1)
    static let bubbleOffsetPoints = CGPoint(x: 28, y: -24)
    static let bubbleMinimumWidthPoints: CGFloat = 70
    static let bubbleTextPaddingPoints: CGFloat = 30
    static let bubbleCornerRadiusPoints: CGFloat = 5
    /// 起笔点在气泡左边往右几点
    static let textOriginXPoints: CGFloat = 12
    /// 默认字号 12 点（1 倍屏 16 像素），和飞书文字工具一样
    static let defaultFontSizePoints: CGFloat = AnnotationTextMetrics.feishuDefaultFontSizePoints
    static let bubbleColor = NSColor(srgbRed: 49 / 255, green: 53 / 255, blue: 65 / 255, alpha: 0.88)
    static let textColor = NSColor.white

    /// 气泡高度（飞书实测）：默认字号（16 像素）47，字号 16 档（21.33 像素）55，字号 24 档（32 像素）69；
    /// 中间字号按这几档连线取，两头沿用最边上那一档的斜率。fontSize 是 1 倍屏上的像素数。
    static func bubbleHeightPoints(fontSize: CGFloat) -> CGFloat {
        interpolated(fontSize, through: [(16, 47), (21.33, 55), (32, 69)]).rounded()
    }

    /// 基线离气泡顶边多远：把「上升高度 + 下降高度」那么高的一行放在气泡正中，再往下走一个上升高度，
    /// 最后整个向下取整到整点。默认字号 29，16 档 35，24 档 46——三个都拿飞书出的图核对过，字底正好落在整数像素行上。
    /// 上升、下降高度用字体原始的小数，不先取整：先取整的话 16 档（上升 20.625、下降 4.4995）会算成 36，比飞书低 1 点。
    /// 三个参数都用点（1 倍屏 = 像素），descender 传正数。
    static func textBaselineOffsetPoints(bubbleHeight: CGFloat, ascender: CGFloat, descender: CGFloat) -> CGFloat {
        ((bubbleHeight - (ascender + descender)) / 2 + ascender).rounded(.down)
    }

    /// 小尾巴的轮廓（相对锚点的三个点，y 向下为正）：一个尖朝左的三角形，和字号无关。
    /// 飞书实测（fs-c-tagCol2）：尖端在 (ax+20, ay−1)，正对圆点的中心；底边正好贴在气泡的左沿 x = ax+28 上，
    /// 从 ay−8 到 ay+6，上下各 7 点。拿这个三角形算出来的每个像素的覆盖率，和飞书出的图逐个像素核对过
    /// （14 行 × 12 列，平均差 0.001）。底边不能再往气泡里挪：挪进去 1 点，斜边跟着外移，靠气泡那头会胖出 1 点
    /// （实测 20 个像素对不上）。接缝不用担心，尾巴和气泡是拼成一个整体一次填色的。
    static func tailOutlinePoints() -> [CGPoint] {
        [
            CGPoint(x: 20, y: -1),
            CGPoint(x: bubbleOffsetPoints.x, y: -8),
            CGPoint(x: bubbleOffsetPoints.x, y: 6),
        ]
    }

    /// 按几档实测点连线取值：在相邻两档之间走直线，两头沿用最边上那一档的斜率。
    private static func interpolated(_ x: CGFloat, through points: [(CGFloat, CGFloat)]) -> CGFloat {
        guard let first = points.first, let last = points.last, points.count >= 2 else { return 0 }
        if x <= first.0 {
            let next = points[1]
            return first.1 + (x - first.0) * (next.1 - first.1) / (next.0 - first.0)
        }
        if x >= last.0 {
            let previous = points[points.count - 2]
            return last.1 + (x - last.0) * (last.1 - previous.1) / (last.0 - previous.0)
        }
        for (a, b) in zip(points, points.dropFirst()) where x >= a.0 && x <= b.0 {
            return a.1 + (x - a.0) * (b.1 - a.1) / (b.0 - a.0)
        }
        return last.1
    }

    static func defaultFontPixelSize(pixelsPerPoint: CGFloat) -> CGFloat {
        AnnotationTextMetrics.feishuDefaultFontPixelSize(pixelsPerPoint: pixelsPerPoint)
    }

    /// 标签里的字（飞书同款系统字体 Regular）：按名义字号的点数取光学字号。fontSize 是名义字号的像素数（当前单位），
    /// pixelsPerPoint 是 1 点等于几个当前单位。
    static func font(fontSize: CGFloat, pixelsPerPoint: CGFloat) -> NSFont {
        AnnotationTextMetrics.feishuFont(nominalPixels: max(1, fontSize), pixelsPerPoint: pixelsPerPoint, weight: .regular)
    }

    /// 一段标签文字的宽度（当前单位）：字体固定是飞书同款系统 Regular，中文是取整字号的苹方；换行当成空格，标签只有一行。
    /// 按实际画出来的排版量：只拿系统字体去量的话，汉字会走系统的备选字体（比实际画的苹方窄 1–2 点，
    /// 「中文」在 24 档会量成 61 而不是 64，气泡跟着窄 3 点）。
    static func textAdvance(_ text: String, fontSize: CGFloat, pixelsPerPoint: CGFloat) -> CGFloat {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        let nominal = max(1, fontSize)
        let laidOut = AnnotationTextMetrics.feishuText(
            singleLine,
            font: font(fontSize: nominal, pixelsPerPoint: pixelsPerPoint),
            bold: false,
            attributes: [:],
            chineseSize: nominal
        )
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(laidOut.attributed), nil, nil, nil))
    }

    /// 文字宽度换成整点（1 倍屏 = 整像素）再加留白：四舍五入，正好一半时向下
    /// （飞书默认字号量到的 34 个气泡：字宽小数 < 0.5 的都向下、≥ 0.5 的都向上，4 个 N 正好 47.5 取 47）
    static func roundedTextAdvancePoints(_ textAdvancePoints: CGFloat) -> CGFloat {
        (textAdvancePoints - 0.5).rounded(.up)
    }

    /// 标签的全部几何。anchor、fontSize、textAdvance 用同一单位（成品上是图片像素），pixelsPerPoint 是这个单位下「1 点」的长度。
    static func layout(anchor: CGPoint, text: String, fontSize: CGFloat, pixelsPerPoint: CGFloat) -> Layout {
        layout(anchor: anchor, textAdvance: textAdvance(text, fontSize: fontSize, pixelsPerPoint: pixelsPerPoint), fontSize: fontSize, pixelsPerPoint: pixelsPerPoint)
    }

    static func layout(anchor: CGPoint, textAdvance: CGFloat, fontSize: CGFloat, pixelsPerPoint: CGFloat) -> Layout {
        let p = pixelsPerPoint
        let nominal = max(1, fontSize)
        let textFont = font(fontSize: nominal, pixelsPerPoint: p)
        let bubbleHeight = bubbleHeightPoints(fontSize: nominal / p) * p
        // 飞书同款：文字宽度先四舍五入成整点再加两边留白，最窄 70
        let bubbleWidth = max(
            bubbleMinimumWidthPoints * p,
            roundedTextAdvancePoints(textAdvance / p) * p + bubbleTextPaddingPoints * p
        )
        let bubble = CGRect(
            x: anchor.x + bubbleOffsetPoints.x * p,
            y: anchor.y + bubbleOffsetPoints.y * p,
            width: bubbleWidth,
            height: bubbleHeight
        )
        let dot = CGRect(
            x: anchor.x + dotOffsetPoints.x * p,
            y: anchor.y + dotOffsetPoints.y * p,
            width: dotSidePoints * p,
            height: dotSidePoints * p
        )
        let tail = CGMutablePath()
        var first = true
        for point in tailOutlinePoints() {
            let vertex = CGPoint(x: anchor.x + point.x * p, y: anchor.y + point.y * p)
            if first {
                tail.move(to: vertex)
                first = false
            } else {
                tail.addLine(to: vertex)
            }
        }
        tail.closeSubpath()
        let textOrigin = CGPoint(
            x: bubble.minX + textOriginXPoints * p,
            y: bubble.minY + textBaselineOffsetPoints(
                bubbleHeight: bubbleHeight / p,
                ascender: textFont.ascender / p,
                descender: -textFont.descender / p
            ) * p
        )
        return Layout(
            anchor: anchor,
            fontSize: fontSize,
            textAdvance: textAdvance,
            font: textFont,
            chinesePixelSize: AnnotationTextMetrics.feishuChinesePixelSize(nominalPixels: nominal),
            dot: dot,
            tail: tail,
            bubble: bubble,
            textOrigin: textOrigin
        )
    }

    /// 刚放下、还没写字的标签外框（归一化坐标）。imageSize 是图片像素数，anchor 是归一化坐标；
    /// fontSize 不写 = 默认字号（图片像素）。
    static func defaultRect(
        anchor: CGPoint,
        imageSize: CGSize,
        text: String = "",
        pixelsPerPoint: CGFloat = 1,
        fontSize: CGFloat? = nil
    ) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let pixelAnchor = CGPoint(x: anchor.x * imageSize.width, y: anchor.y * imageSize.height)
        let bounds = layout(
            anchor: pixelAnchor,
            text: text,
            fontSize: fontSize ?? defaultFontPixelSize(pixelsPerPoint: pixelsPerPoint),
            pixelsPerPoint: pixelsPerPoint
        ).bounds
        return CGRect(
            x: bounds.minX / imageSize.width,
            y: bounds.minY / imageSize.height,
            width: bounds.width / imageSize.width,
            height: bounds.height / imageSize.height
        )
    }

    /// 标签文字的行高（按图高比例），字号 = 默认 16 像素 × 每点几个像素；fontSize 不写 = 默认字号
    static func normalizedLineHeight(
        imagePixelHeight: CGFloat,
        pixelsPerPoint: CGFloat = 1,
        fontSize: CGFloat? = nil
    ) -> CGFloat {
        AnnotationTextMetrics.normalizedLineHeight(
            fontPixelSize: fontSize ?? defaultFontPixelSize(pixelsPerPoint: pixelsPerPoint),
            imagePixelHeight: imagePixelHeight
        )
    }
}


/// 全图斜排水印（飞书水印工具同款）。数字是 2026-12-20 拿飞书出的图量的（长度按屏幕点算，1 倍屏 1 点 = 1 像素；
/// 字号按 4/3 像素的「点」算，和文字标注一致）：
/// - 字：苹方 Medium 字重（PingFang SC Medium），10.5 点（14 像素），不随图片大小变（540×350、1080×350、540×700、
///   270×175 的飞书样图和 1080×700 的同一区域一个像素不差）。系统 44 款字体逐个比对，苹方 Medium 和系统字体 Medium
///   14 像素最像（墨迹重合 0.858 / 0.851，其余都不到 0.83）；苹方的每个字的位置更贴近，所以选它。
///   同样的字、同样的位置，用苹果的画法重画飞书的字，最多只能重合 0.94–0.96（飞书画字的引擎和苹果的有细微差别）
/// - 方向：向右上方抬 15°
/// - 颜色：选中的色点 × 不透明度（默认 30 %）
/// - 排布：横平竖直的方格，不隔行错位，第一格钉在图片左上角，和选区多大无关。
///   设 W = 这行字的墨迹宽度（像素）：
///   格子宽 = round(W ÷ cos15° + 85)，格子高 = round(W × tan15° + 100)；
///   每格里基线左端在 (15.25, 25.9 + W × sin15°)。
///   飞书三张不同文字的样图（W = 48 / 97 / 135）的格子是 136×113 / 186×126 / 225×136，和这个式子都对得上（差 1 像素以内）。
/// - 飞书水印输入框里取样时只显示 16 个字（"SampleSampleSamp"），是输入框有 16 字上限还是取样时漏打了 2 个键没核实，
///   所以 Rune 不限字数。
enum AnnotationWatermarkMetrics {
    /// Y-down 坐标里的旋转角：负角 = 逆时针 = 文字右端抬高 15°
    static let tiltAngle: CGFloat = -15 * .pi / 180
    static let opacity: CGFloat = 0.30
    /// 字号 10.5 点 = 1 倍屏 14 像素
    static let fontSizePoints: CGFloat = 10.5
    /// 一格里文字四周留的空隙（屏幕点，1 倍屏 = 像素）：横向 85、纵向 100
    static let horizontalGapPoints: CGFloat = 85
    static let verticalGapPoints: CGFloat = 100
    /// 基线左端在格子里的位置（屏幕点，1 倍屏 = 像素）：x 固定 15.25；y = 25.9 + W × sin15°
    static let penXPoints: CGFloat = 15.25
    static let penYBasePoints: CGFloat = 25.9

    struct Tile {
        /// 相邻两格的间距（像素）
        let pitch: CGSize
        /// 每格里文字基线的左端相对格子左上角的位置（像素）
        let textOrigin: CGPoint
    }

    /// textInkWidth 是这行字的墨迹宽度（不含两端空白），pixelsPerPoint 是同一单位下一个屏幕点的长度。
    static func tile(textInkWidth: CGFloat, pixelsPerPoint: CGFloat) -> Tile {
        guard textInkWidth.isFinite, textInkWidth > 0, pixelsPerPoint.isFinite, pixelsPerPoint > 0 else {
            return Tile(pitch: .zero, textOrigin: .zero)
        }
        let cosine = abs(cos(tiltAngle))
        let sine = abs(sin(tiltAngle))
        // 换算成屏幕点、按整点取整（1 倍屏上就是按像素取整），再换回原单位
        let widthPoints = textInkWidth / pixelsPerPoint
        let pitch = CGSize(
            width: ((widthPoints / cosine + horizontalGapPoints).rounded()) * pixelsPerPoint,
            height: ((widthPoints * sine / cosine + verticalGapPoints).rounded()) * pixelsPerPoint
        )
        let textOrigin = CGPoint(
            x: penXPoints * pixelsPerPoint,
            y: (penYBasePoints + widthPoints * sine) * pixelsPerPoint
        )
        return Tile(pitch: pitch, textOrigin: textOrigin)
    }

    static func fontPixelSize(pixelsPerPoint: CGFloat) -> CGFloat {
        fontSizePoints * 4 / 3 * pixelsPerPoint
    }

    /// 水印固定用的字体：苹方 Medium；系统里没有苹方就退回系统字体 Medium
    static let fontName: String = "PingFangSC-Medium"
    static func font(size: CGFloat) -> NSFont {
        NSFont(name: fontName, size: max(1, size)) ?? AnnotationFixedFont.medium(size: size)
    }

    /// 水印字号换算成行高（按图高比例）
    static func normalizedLineHeight(imagePixelHeight: CGFloat, pixelsPerPoint: CGFloat = 1) -> CGFloat {
        AnnotationTextMetrics.normalizedLineHeight(
            fontPixelSize: fontPixelSize(pixelsPerPoint: pixelsPerPoint),
            imagePixelHeight: imagePixelHeight
        )
    }

    static func defaultText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let stamp = formatter.string(from: Date())
        let name = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Rune · \(stamp)" : "\(name) · \(stamp)"
    }
}


/// 箭头外形（飞书同款）。尺寸是 2026-12-19 在飞书上画 27 根长短、方向各不相同的箭头，
/// 拿飞书出的图逐像素量出来的（按这些尺寸重画，和飞书的墨迹重合 98.5%–99.6%）。
/// 一根箭头是一个实心轮廓：由细变粗的杆 + 带圆角的三角头。坐标单位与传入的点相同。
/// - 笔宽 w（细 / 中 / 粗 = 4 / 10 / 16）
/// - 杆：起点处是平头，粗 T0 = 0.405·w + 3.5；沿杆线性长到 2.95·T0，到箭头后沿为止
/// - 头：宽 H = 2·w + 24；尖端在鼠标终点再往前 3 像素，后沿在尖端往前 H 处；
///   两条斜边的斜率是 1:2，延长线交于尖端往后 3.62 处；后沿两角圆角半径 3；
///   尖端是一段半径 2.9 的圆弧，圆心在轴线上
/// - 拖动长度不到 100 的短箭头：整体按 长度÷100 缩小（头的宽、圆角、尖端超出量都乘它，杆在起点处的粗细乘它的平方）。
///   2026-12-20 拿飞书 3 张短箭头样图（细 / 中 / 粗各 13 根，长度 10–90）核对：重合 0.968–0.979。
///   残留：飞书的缩小是分段的（杆起点粗细按 0.5 像素一档跳，长度 33、67 附近换挡），这里是连续缩放
enum AnnotationArrowMetrics {
    static let fullSizeLength: CGFloat = 100

    /// 杆在起点处的粗细
    static func shaftTailWidth(lineWidth: CGFloat) -> CGFloat {
        0.405 * lineWidth + 3.5
    }

    /// 杆到箭头后沿时长到起点的几倍
    static let shaftTaper: CGFloat = 2.95

    /// 箭头头的宽度
    static func headWidth(lineWidth: CGFloat) -> CGFloat {
        2 * lineWidth + 24
    }

    /// 尖端越过鼠标终点的距离
    static let tipOvershoot: CGFloat = 3
    /// 斜边在尖端所在横线上的半宽（决定斜边离轴线多远）
    static let edgeHalfWidthAtTip: CGFloat = 1.81
    static let backCornerRadius: CGFloat = 3
    static let tipRadius: CGFloat = 2.9
}

struct AnnotationArrowGeometry {
    /// 实心轮廓（杆 + 头是同一条路径里的两个子路径），在传入的坐标系里。
    let outline: CGPath

    /// - Parameters:
    ///   - lineWidth: 笔宽，单位和 start / end 相同（屏幕上是点，烘焙到图上是像素）
    init?(start: CGPoint, end: CGPoint, lineWidth: CGFloat) {
        let deltaX = end.x - start.x
        let deltaY = end.y - start.y
        let length = hypot(deltaX, deltaY)
        guard length > 0.5, lineWidth.isFinite, lineWidth > 0 else { return nil }

        // 轴向 = 沿箭头方向（终点处为 0，往尖端为正）；横向 = 面朝箭头方向时右手边为正
        let axis = CGPoint(x: deltaX / length, y: deltaY / length)
        let lateral = CGPoint(x: -axis.y, y: axis.x)
        let axisAngle = atan2(axis.y, axis.x)
        func point(_ axial: CGFloat, _ side: CGFloat) -> CGPoint {
            CGPoint(x: end.x + axis.x * axial + lateral.x * side, y: end.y + axis.y * axial + lateral.y * side)
        }

        let scale = min(1, length / AnnotationArrowMetrics.fullSizeLength)
        let isShort = scale < 1
        let tailWidth = AnnotationArrowMetrics.shaftTailWidth(lineWidth: lineWidth) * (isShort ? scale * scale : 1)
        let headWidth = AnnotationArrowMetrics.headWidth(lineWidth: lineWidth) * scale
        let corner = AnnotationArrowMetrics.backCornerRadius * scale
        let tipRadius = AnnotationArrowMetrics.tipRadius * scale
        let tip = AnnotationArrowMetrics.tipOvershoot * scale
        let backEdge = tip - headWidth
        let apex = tip + 2 * AnnotationArrowMetrics.edgeHalfWidthAtTip * scale
        let shoulder = apex - headWidth
        let tipCenter = CGPoint(x: tip - tipRadius, y: 0)

        let path = CGMutablePath()

        // 杆：起点平头，到箭头后沿为止
        let baseWidth = tailWidth * AnnotationArrowMetrics.shaftTaper / (isShort ? scale : 1)
        path.move(to: point(-length, -tailWidth / 2))
        path.addLine(to: point(backEdge, -baseWidth / 2))
        path.addLine(to: point(backEdge, baseWidth / 2))
        path.addLine(to: point(-length, tailWidth / 2))
        path.closeSubpath()

        // 头：后沿 → 后沿右角圆角 → 右肩 → 右斜边 → 尖端圆弧 → 左斜边 → 左肩 → 后沿左角圆角
        path.move(to: point(backEdge, -headWidth / 2 + corner))
        path.addLine(to: point(backEdge, headWidth / 2 - corner))
        path.addArc(
            center: point(backEdge + corner, headWidth / 2 - corner),
            radius: corner,
            startAngle: axisAngle + .pi,
            endAngle: axisAngle + .pi / 2,
            clockwise: true
        )
        path.addLine(to: point(shoulder, headWidth / 2))

        // 尖端圆弧与右斜边的切点 = 圆心在右斜边上的垂足；右斜边过 (tip, edgeHalfWidth)、方向 (2, -1)
        let edgeStart = CGPoint(x: tip, y: AnnotationArrowMetrics.edgeHalfWidthAtTip * scale)
        let edgeDirection = CGPoint(x: 2 / sqrt(5), y: -1 / sqrt(5))
        let toCenter = CGPoint(x: tipCenter.x - edgeStart.x, y: tipCenter.y - edgeStart.y)
        let alongEdge = toCenter.x * edgeDirection.x + toCenter.y * edgeDirection.y
        let tangent = CGPoint(x: edgeStart.x + edgeDirection.x * alongEdge, y: edgeStart.y + edgeDirection.y * alongEdge)
        let tangentAngle = atan2(tangent.y - tipCenter.y, tangent.x - tipCenter.x)
        path.addArc(
            center: point(tipCenter.x, tipCenter.y),
            radius: tipRadius,
            startAngle: axisAngle + tangentAngle,
            endAngle: axisAngle - tangentAngle,
            clockwise: true
        )
        path.addLine(to: point(shoulder, -headWidth / 2))
        path.addLine(to: point(backEdge + corner, -headWidth / 2))
        path.addArc(
            center: point(backEdge + corner, -headWidth / 2 + corner),
            radius: corner,
            startAngle: axisAngle - .pi / 2,
            endAngle: axisAngle - .pi,
            clockwise: true
        )
        path.closeSubpath()

        outline = path
    }
}


struct AnnotationItem: Identifiable, Equatable {
    let id: UUID
    var tool: AnnotationTool
    var rect: CGRect
    var points: [CGPoint]
    var swatch: AnnotationSwatch
    var strokeWidth: CGFloat
    var redactionDensity: CGFloat
    var text: String
    var textLineHeight: CGFloat
    var fontName: String
    var isBold: Bool
    var isItalic: Bool
    var isUnderline: Bool
    var textAlignment: NSTextAlignment
    /// 笔宽换算：屏幕上 1 点等于几个图片像素。确认台上画的标注按图片的显示比例填
    /// （1 倍屏上就是 1，笔宽 4 = 图上 4 像素）；nil = 编辑器里的标注，沿用旧算法（图的长边 ÷ 900）。
    var strokePixelsPerPoint: CGFloat?

    /// 屏幕 / 成品上 1 点等于几个图片像素。nil（编辑器里的旧标注）按 1 算：飞书的尺寸都以点为单位，
    /// 而标注落在成品上，成品 1 像素就是 1 点（1 倍屏）。
    var annotationPixelsPerPoint: CGFloat {
        let value = strokePixelsPerPoint ?? 1
        return (value.isFinite && value > 0) ? value : 1
    }

    init(
        id: UUID = UUID(),
        tool: AnnotationTool,
        rect: CGRect,
        points: [CGPoint] = [],
        swatch: AnnotationSwatch,
        strokeWidth: CGFloat,
        redactionDensity: CGFloat? = nil,
        text: String = "",
        textLineHeight: CGFloat = AnnotationTextMetrics.defaultNormalizedLineHeight,
        fontName: String = AnnotationTextMetrics.defaultFontName,
        isBold: Bool = false,
        isItalic: Bool = false,
        isUnderline: Bool = false,
        textAlignment: NSTextAlignment = .left,
        strokePixelsPerPoint: CGFloat? = nil
    ) {
        self.id = id
        self.tool = tool
        self.rect = rect
        self.points = points
        self.swatch = swatch
        self.strokeWidth = strokeWidth
        // 没指定强度就用这个工具在飞书上的默认档
        self.redactionDensity = redactionDensity ?? AnnotationRedactionStrength.defaultDensity(for: tool)
        self.text = text
        self.textLineHeight = textLineHeight
        self.fontName = fontName
        self.isBold = isBold
        self.isItalic = isItalic
        self.isUnderline = isUnderline
        self.textAlignment = textAlignment
        self.strokePixelsPerPoint = strokePixelsPerPoint
    }

    func resolvedFont(size: CGFloat) -> NSFont {
        AnnotationTextMetrics.resolvedFont(
            name: fontName, size: size, bold: isBold, italic: isItalic
        )
    }

    /// 飞书同款的取法（成品、确认台量尺寸、编辑器预览都用它）：size 是名义字号的像素数（当前单位），
    /// pixelsPerPoint 是 1 点等于几个当前单位。系统字体按名义字号的点数取光学字号，英文在 16 / 24 / 36 档小 2 %；
    /// 用户自己挑的字体照旧。中文不在这里管：排字时由 feishuText 用名义字号的像素数取整后交给苹方。
    func resolvedFont(size: CGFloat, pixelsPerPoint: CGFloat) -> NSFont {
        guard fontName.isEmpty, pixelsPerPoint.isFinite, pixelsPerPoint > 0, size.isFinite, size > 0 else {
            return resolvedFont(size: size)
        }
        let font = AnnotationTextMetrics.feishuTextFont(
            nominalPixels: size,
            pixelsPerPoint: pixelsPerPoint,
            weight: isBold ? .bold : .regular
        )
        guard isItalic else { return font }
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: font.pointSize) ?? font
    }

    var bounds: CGRect {
        switch tool {
        case .select:
            return rect.standardized

        case .line, .arrow, .freehand:
            let boundsPoints = tool == .arrow ? arrowPoints : points
            guard let first = boundsPoints.first else { return rect.standardized }
            let bounds = boundsPoints.dropFirst().reduce(CGRect(origin: first, size: .zero)) { rect, point in
                rect.union(CGRect(origin: point, size: .zero))
            }
            return bounds.standardized
        case .rectangle, .filledRectangle, .ellipse, .highlight, .numberedCircle, .pixelate, .blur, .spotlight, .text, .watermark, .tag:
            return rect.standardized
        }
    }

    var controlPoint: CGPoint? {
        guard tool == .arrow,
              let start = points.first,
              let end = points.last else {
            return nil
        }

        if points.count >= 3 {
            return points[1]
        }

        return CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
    }

    var arrowCurveHandle: CGPoint? {
        guard tool == .arrow,
              let start = points.first,
              let end = points.last,
              let control = controlPoint else {
            return nil
        }

        return CGPoint(
            x: 0.25 * start.x + 0.5 * control.x + 0.25 * end.x,
            y: 0.25 * start.y + 0.5 * control.y + 0.25 * end.y
        )
    }

    static func arrowControlPoint(forApex apex: CGPoint, start: CGPoint, end: CGPoint) -> CGPoint {
        let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        return CGPoint(x: 2 * apex.x - mid.x, y: 2 * apex.y - mid.y)
    }

    func isRenderable(minimumSize: CGFloat, allowEmptyText: Bool = false) -> Bool {
        switch tool {
        case .select:
            return false

        case .line:
            guard points.count == 2 else { return false }
            return hypot(points[0].x - points[1].x, points[0].y - points[1].y) >= minimumSize
        case .arrow:
            guard let start = points.first,
                  let end = points.last else {
                return false
            }

            return hypot(start.x - end.x, start.y - end.y) >= minimumSize
        case .freehand:
            guard points.count >= 2 else { return false }
            return pathLength(points) >= minimumSize
        case .rectangle, .filledRectangle, .ellipse, .highlight, .numberedCircle, .pixelate, .blur, .spotlight, .tag:
            return bounds.width >= minimumSize && bounds.height >= minimumSize
        case .text:
            return bounds.width >= minimumSize
                && bounds.height >= minimumSize
                && (allowEmptyText || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        case .watermark:
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func hitTest(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        switch tool {
        case .select:
            return false

        case .line:
            guard let start = points.first,
                  let end = points.last else {
                return false
            }

            return distance(from: point, toSegmentFrom: start, to: end) <= tolerance

        case .freehand:
            guard points.count >= 2 else { return false }
            for index in 1..<points.count {
                if distance(from: point, toSegmentFrom: points[index - 1], to: points[index]) <= tolerance {
                    return true
                }
            }
            return false

        case .arrow:
            guard let start = points.first,
                  let controlPoint,
                  let end = points.last else {
                return false
            }

            return distance(from: point, toQuadraticFrom: start, control: controlPoint, to: end) <= tolerance

        case .rectangle, .filledRectangle, .highlight, .pixelate, .blur, .spotlight, .text, .watermark, .tag:
            return bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)

        case .ellipse, .numberedCircle:
            let expandedBounds = bounds.insetBy(dx: -tolerance, dy: -tolerance)
            guard expandedBounds.width > 0, expandedBounds.height > 0 else { return false }

            let center = CGPoint(x: expandedBounds.midX, y: expandedBounds.midY)
            let normalizedX = (point.x - center.x) / (expandedBounds.width / 2)
            let normalizedY = (point.y - center.y) / (expandedBounds.height / 2)
            return normalizedX * normalizedX + normalizedY * normalizedY <= 1
        }
    }

    func offsetBy(_ delta: CGPoint) -> AnnotationItem {
        var item = self
        item.rect = rect.offsetBy(dx: delta.x, dy: delta.y)
        item.points = points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
        return item
    }

    func withEndpoint(_ handle: AnnotationResizeHandle, movedTo point: CGPoint) -> AnnotationItem {
        guard tool.usesEndpoints else { return self }

        var item = self
        if item.points.count < 2 {
            let fallback = item.points.first ?? point
            item.points = [fallback, fallback]
        }

        switch handle {
        case .start:
            item.ensureArrowPointStorage()
            item.points[0] = point
        case .control:
            guard item.tool == .arrow else { return self }
            item.ensureArrowPointStorage()
            item.points[1] = point
        case .end:
            item.ensureArrowPointStorage()
            item.points[item.points.count - 1] = point
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            return self
        }

        item.rect = item.bounds
        return item
    }

    func resized(to newBounds: CGRect) -> AnnotationItem {
        let oldBounds = bounds.standardized
        guard oldBounds.width > 0, oldBounds.height > 0 else {
            var item = self
            item.rect = newBounds
            return item
        }

        var item = self
        item.rect = newBounds
        item.points = points.map { point in
            CGPoint(
                x: newBounds.minX + ((point.x - oldBounds.minX) / oldBounds.width) * newBounds.width,
                y: newBounds.minY + ((point.y - oldBounds.minY) / oldBounds.height) * newBounds.height
            )
        }
        return item
    }

    private var arrowPoints: [CGPoint] {
        guard tool == .arrow,
              let start = points.first,
              let controlPoint,
              let end = points.last else {
            return points
        }

        return [start, controlPoint, end]
    }

    private mutating func ensureArrowPointStorage() {
        guard tool == .arrow,
              points.count == 2,
              let start = points.first,
              let end = points.last else {
            return
        }

        points = [start, CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2), end]
    }

    private func pathLength(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 2 else { return 0 }

        var length: CGFloat = 0
        for index in 1..<points.count {
            let previous = points[index - 1]
            let current = points[index]
            length += hypot(current.x - previous.x, current.y - previous.y)
        }
        return length
    }

    private func distance(from point: CGPoint, toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy

        guard lengthSquared > 0 else {
            return hypot(point.x - start.x, point.y - start.y)
        }

        let projection = ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared
        let clampedProjection = min(max(projection, 0), 1)
        let closest = CGPoint(
            x: start.x + clampedProjection * dx,
            y: start.y + clampedProjection * dy
        )

        return hypot(point.x - closest.x, point.y - closest.y)
    }

    private func distance(from point: CGPoint, toQuadraticFrom start: CGPoint, control: CGPoint, to end: CGPoint) -> CGFloat {
        var shortestDistance = CGFloat.greatestFiniteMagnitude
        var previous = start

        for step in 1...16 {
            let t = CGFloat(step) / 16
            let current = quadraticPoint(start: start, control: control, end: end, t: t)
            shortestDistance = min(shortestDistance, distance(from: point, toSegmentFrom: previous, to: current))
            previous = current
        }

        return shortestDistance
    }

    private func quadraticPoint(start: CGPoint, control: CGPoint, end: CGPoint, t: CGFloat) -> CGPoint {
        let first = CGPoint(
            x: start.x + (control.x - start.x) * t,
            y: start.y + (control.y - start.y) * t
        )
        let second = CGPoint(
            x: control.x + (end.x - control.x) * t,
            y: control.y + (end.y - control.y) * t
        )

        return CGPoint(
            x: first.x + (second.x - first.x) * t,
            y: first.y + (second.y - first.y) * t
        )
    }

    func remapped(from cropRect: CGRect) -> AnnotationItem {
        guard cropRect.width > 0, cropRect.height > 0 else { return self }
        var item = self
        item.rect = CGRect(
            x: (rect.origin.x - cropRect.origin.x) / cropRect.width,
            y: (rect.origin.y - cropRect.origin.y) / cropRect.height,
            width: rect.width / cropRect.width,
            height: rect.height / cropRect.height
        )
        item.points = points.map { p in
            CGPoint(
                x: (p.x - cropRect.origin.x) / cropRect.width,
                y: (p.y - cropRect.origin.y) / cropRect.height
            )
        }
        item.textLineHeight = textLineHeight / cropRect.height
        return item
    }
}

enum AnnotationTool: String, CaseIterable, Identifiable, Codable {
    case select
    case rectangle
    case filledRectangle
    case ellipse
    case line
    case arrow
    case freehand
    case highlight
    case text
    case numberedCircle
    case pixelate
    case blur
    case spotlight
    case watermark
    case tag

    var id: String { rawValue }

    var title: String {
        switch self {
        case .select: "选择"
        case .rectangle: "方框"
        case .filledRectangle: "实心方框"
        case .ellipse: "圆形"
        case .line: "直线"
        case .arrow: "箭头"
        case .freehand: "画笔"
        case .highlight: "高亮"
        case .text: "文字"
        case .numberedCircle: "编号"
        case .pixelate: "像素化"
        case .blur: "打码"
        case .spotlight: "聚光"
        case .watermark: "水印"
        case .tag: "标签"
        }
    }

    var systemImage: String {
        switch self {
        case .select: "hand.point.up.left"
        case .rectangle: "rectangle"
        case .filledRectangle: "square.fill"
        case .ellipse: "circle"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .freehand: "scribble"
        case .highlight: "highlighter"
        case .text: "t.square"
        case .numberedCircle: "1.circle.fill"
        case .pixelate: "app.background.dotted"
        case .blur: "drop.fill"
        case .spotlight: "light.max"
        case .watermark: "seal"
        case .tag: "tag.fill"
        }
    }

    var isFilledShape: Bool {
        self == .filledRectangle
    }

    var usesEndpoints: Bool {
        self == .line || self == .arrow
    }

    var isRedactionTool: Bool {
        self == .pixelate || self == .blur
    }

    /// 「密度」滑杆管得到的工具：马赛克、模糊、聚光、高亮
    var usesRedactionStrength: Bool {
        isRedactionTool || self == .spotlight || self == .highlight
    }

    var isSpotlightTool: Bool {
        self == .spotlight
    }

    var supportsAspectLock: Bool {
        switch self {
        case .rectangle, .filledRectangle, .ellipse, .highlight, .spotlight:
            true
        case .select, .line, .arrow, .freehand, .numberedCircle, .pixelate, .blur, .text, .watermark, .tag:
            false
        }
    }

    var createsAnnotation: Bool {
        self != .select
    }
}

struct AnnotationSwatch: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let alpha: CGFloat

    init(_ id: String, title: String, red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) {
        self.id = id
        self.title = title
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var numberedCircleTextColor: Color {
        isLight ? .black : .white
    }

    var numberedCircleTextNSColor: NSColor {
        isLight ? .black : .white
    }

    var numberedCircleOutlineColor: Color {
        isLight ? Color.black.opacity(0.22) : Color.white.opacity(0.42)
    }

    var numberedCircleOutlineNSColor: NSColor {
        isLight ? NSColor.black.withAlphaComponent(0.22) : NSColor.white.withAlphaComponent(0.42)
    }

    private var isLight: Bool {
        (0.299 * red + 0.587 * green + 0.114 * blue) > 0.68
    }

    // 前七个是飞书的色板，数值照飞书出的图量的（sRGB 0–255）；后面是 Rune 编辑器里的补充色。
    static let red = AnnotationSwatch("red", title: "红色", red: 245 / 255, green: 74 / 255, blue: 69 / 255)
    static let yellow = AnnotationSwatch("yellow", title: "黄色", red: 255 / 255, green: 198 / 255, blue: 10 / 255)
    static let green = AnnotationSwatch("green", title: "绿色", red: 53 / 255, green: 189 / 255, blue: 75 / 255)
    static let blue = AnnotationSwatch("blue", title: "蓝色", red: 51 / 255, green: 109 / 255, blue: 244 / 255)
    static let black = AnnotationSwatch("black", title: "黑色", red: 0, green: 0, blue: 0)
    static let grey = AnnotationSwatch("grey", title: "灰色", red: 143 / 255, green: 149 / 255, blue: 158 / 255)
    static let white = AnnotationSwatch("white", title: "白色", red: 255 / 255, green: 255 / 255, blue: 255 / 255)
    static let orange = AnnotationSwatch("orange", title: "橙色", red: 1.0, green: 0.53, blue: 0.08)
    static let purple = AnnotationSwatch("purple", title: "紫色", red: 0.55, green: 0.30, blue: 0.95)
    static let pink = AnnotationSwatch("pink", title: "粉色", red: 1.0, green: 0.18, blue: 0.43)
    static let turquoise = AnnotationSwatch("turquoise", title: "青绿色", red: 0.20, green: 0.77, blue: 0.72)
    /// 芥末黄：沉稳的高级黄
    static let mustard = AnnotationSwatch("mustard", title: "芥末黄", red: 0.85, green: 0.64, blue: 0.25)
    /// 琥珀：黄向暖橙过渡
    static let amber = AnnotationSwatch("amber", title: "琥珀", red: 0.90, green: 0.56, blue: 0.17)
    /// 珊瑚红：沉稳的暖红（非艳红）
    static let coral = AnnotationSwatch("coral", title: "珊瑚红", red: 0.886, green: 0.341, blue: 0.298)
    /// 青碧：专业的青绿（低饱和高级感）
    static let teal = AnnotationSwatch("teal", title: "青碧", red: 0.122, green: 0.639, blue: 0.588)
    /// 靛蓝：克制的深蓝（区别于系统默认蓝）
    static let indigo = AnnotationSwatch("indigo", title: "靛蓝", red: 0.298, green: 0.373, blue: 0.835)

    static let allCases: [AnnotationSwatch] = [
        .red, .yellow, .green, .blue, .black, .grey, .white,
        .orange, .purple, .pink, .turquoise, .mustard, .amber, .coral, .teal, .indigo
    ]

    static func custom(from color: Color) -> AnnotationSwatch {
        custom(from: NSColor(color))
    }

    static func custom(from nsColor: NSColor) -> AnnotationSwatch {
        let converted = nsColor.usingColorSpace(.sRGB) ?? nsColor
        let red = converted.redComponent
        let green = converted.greenComponent
        let blue = converted.blueComponent
        let alpha = converted.alphaComponent
        return AnnotationSwatch(
            "custom-\(Int(red * 255))-\(Int(green * 255))-\(Int(blue * 255))-\(Int(alpha * 255))",
            title: "自定义",
            red: red,
            green: green,
            blue: blue,
            alpha: alpha
        )
    }
}
