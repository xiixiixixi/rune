import CoreGraphics
import Foundation
import Testing
@testable import CaptureKit

/// 飞书同款长截图拼接内核（OpenCV ORB 特征点配对）的行为测试。
///
/// 页面用程序生成：白底上排一行行深浅不一的「字」（随机小方块），行与行内容不同，
/// 和真实网页一样在竖直方向上不重复。周期版式的页面则是同一张「卡片」原样重复——
/// 这正是飞书在这类页面上拼错的场景（300 行一拍，59 拍错 3 拍，每拍丢一整张卡片）。
@Suite struct ScrollFeatureStitcherTests {

    private let width = 480
    private let frameHeight = 400
    private let stitcher = ScrollFeatureStitcher()

    // MARK: - 造页面

    fileprivate struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func integer(in range: ClosedRange<Int>) -> Int {
            Int(next() % UInt64(range.count)) + range.lowerBound
        }
    }

    /// 普通页面：内容在竖直方向上不重复。
    private func makePage(rows: Int, seed: UInt64) -> [UInt8] {
        var page = [UInt8](repeating: 255, count: rows * width)
        var generator = Generator(state: seed)
        var y = 24
        while y < rows - 40 {
            let isHeading = generator.integer(in: 1...14) == 1
            let lineHeight = isHeading ? 14 : generator.integer(in: 8...16)
            var x = generator.integer(in: 30...60)
            let end = width - generator.integer(in: 40...90)
            while x < end {
                let glyphWidth = isHeading ? generator.integer(in: 10...40) : generator.integer(in: 2...8)
                let shade = UInt8(truncatingIfNeeded: generator.integer(in: 0...130))
                for gy in 0..<lineHeight where y + gy < rows {
                    for gx in 0..<glyphWidth where x + gx < width {
                        page[(y + gy) * width + x + gx] = shade
                    }
                }
                x += glyphWidth + generator.integer(in: 1...4)
            }
            y += lineHeight + (isHeading ? 22 : generator.integer(in: 6...12))
        }
        return page
    }

    /// 周期版式页面：一张「卡片」原样重复 `period` 行一次。
    private func makePeriodicPage(rows: Int, period: Int, seed: UInt64) -> [UInt8] {
        let tile = makePage(rows: period, seed: seed)
        var page = [UInt8](repeating: 255, count: rows * width)
        for row in 0..<rows {
            let source = row % period
            for x in 0..<width {
                page[row * width + x] = tile[source * width + x]
            }
        }
        return page
    }

    /// 从页面上截一帧（全分辨率行）。
    private func exactFrame(_ page: [UInt8], startRow: Int) -> ScrollGrayFrame {
        let count = width * frameHeight
        let start = startRow * width
        return ScrollGrayFrame(
            pixels: Array(page[start..<(start + count)]), width: width, height: frameHeight
        )
    }

    /// 工作尺度：相邻 2×2 像素取平均（相当于缩到一半）。
    private func workFrame(_ exact: ScrollGrayFrame) -> ScrollGrayFrame {
        let workWidth = exact.width / 2
        let workHeight = exact.height / 2
        var pixels = [UInt8](repeating: 0, count: workWidth * workHeight)
        for y in 0..<workHeight {
            for x in 0..<workWidth {
                let base = (2 * y) * exact.width + 2 * x
                let total = Int(exact.pixels[base]) + Int(exact.pixels[base + 1])
                    + Int(exact.pixels[base + exact.width]) + Int(exact.pixels[base + exact.width + 1])
                pixels[y * workWidth + x] = UInt8((total + 2) / 4)
            }
        }
        return ScrollGrayFrame(pixels: pixels, width: workWidth, height: workHeight)
    }

    private func frame(startRow: Int, page: [UInt8]) -> ScrollFeatureStitcher.Frame? {
        let exact = exactFrame(page, startRow: startRow)
        return stitcher.makeFrame(work: workFrame(exact), exact: exact)
    }

    private func modifiedFrame(
        startRow: Int, page: [UInt8], edit: (inout [UInt8], Int) -> Void
    ) -> ScrollFeatureStitcher.Frame? {
        var buffer = exactFrame(page, startRow: startRow).pixels
        edit(&buffer, width)
        let pixels = ScrollGrayFrame(pixels: buffer, width: width, height: frameHeight)
        return stitcher.makeFrame(work: workFrame(pixels), exact: pixels)
    }

    // MARK: - 用例

    @Test func linksAgainstOpenCV() {
        #expect(ScrollFeatureStitcher.openCVVersion.hasPrefix("4."))
    }

    @Test(arguments: [37, 120, 233, 260])
    func detectsDownwardScroll(rows: Int) throws {
        let page = makePage(rows: 1_400, seed: 7)
        let reference = try #require(frame(startRow: 0, page: page))
        let current = try #require(frame(startRow: rows, page: page))
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.outcome == .moved(rows: rows))
        #expect(report.residual < 1, "合成页面应逐像素重合：\(report)")
        #expect(report.matches >= 16)
    }

    @Test(arguments: [41, 150])
    func detectsUpwardScroll(rows: Int) throws {
        let page = makePage(rows: 1_400, seed: 11)
        let reference = try #require(frame(startRow: rows + 60, page: page))
        let current = try #require(frame(startRow: 60, page: page))
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.outcome == .moved(rows: -rows))
    }

    @Test func identicalFramesAreUnchanged() throws {
        let page = makePage(rows: 1_000, seed: 13)
        let reference = try #require(frame(startRow: 100, page: page))
        let current = try #require(frame(startRow: 100, page: page))
        #expect(stitcher.match(reference: reference, current: current).outcome == .unchanged)
        #expect(stitcher.looksUnchanged(reference: reference, currentExact: exactFrame(page, startRow: 100)))
    }

    @Test func blinkingCaretStillCountsAsUnchanged() throws {
        let page = makePage(rows: 1_000, seed: 17)
        let reference = try #require(frame(startRow: 100, page: page))
        // 一个 10×16 的光标在闪烁：只弄脏 16 行，截尾后仍是「没变」。
        let current = try #require(modifiedFrame(startRow: 100, page: page) { pixels, width in
            for y in 150..<166 {
                for x in 200..<210 { pixels[y * width + x] = 0 }
            }
        })
        #expect(stitcher.match(reference: reference, current: current).outcome == .unchanged)
        #expect(stitcher.looksUnchanged(
            reference: reference, currentExact: exactFrame(page, startRow: 100)
                .withCaret(rows: 150..<166, columns: 200..<210)
        ))
    }

    @Test func localAnimationDoesNotBreakTheMatch() throws {
        let page = makePage(rows: 1_400, seed: 19)
        let reference = try #require(frame(startRow: 0, page: page))
        // 选区里嵌着一段 120×80 的视频：整块换成雪花，其余内容照常滚动 120 行。
        var generator = Generator(state: 23)
        let current = try #require(modifiedFrame(startRow: 120, page: page) { pixels, width in
            for y in 60..<140 {
                for x in 300..<420 { pixels[y * width + x] = UInt8(truncatingIfNeeded: generator.next()) }
            }
        })
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.outcome == .moved(rows: 120), "\(report)")
    }

    /// 动画占了七成的行（右侧四成宽度的轮播横幅翻转 + 一个闪烁方块）时，正确位移的
    /// 得分不能被它们带高。按整行求平均时它们污染经过的每一行（实测动画页上正确位移
    /// 得 25–29 分而被拒，门槛 18）；它们只占两成左右的面积，按块截尾后正好被丢掉。
    @Test func heavyLocalAnimationDoesNotHideTheTrueDisplacement() throws {
        let page = makePage(rows: 1_400, seed: 53)
        let reference = try #require(frame(startRow: 0, page: page))
        let current = try #require(modifiedFrame(startRow: 120, page: page) { pixels, width in
            // 轮播横幅翻转成反色：160 行（约六成的重叠高度）× 右侧四成宽度
            for y in 30..<190 {
                for x in 320..<474 { pixels[y * width + x] = 255 - pixels[y * width + x] }
            }
            // 左侧一个方块闪烁（涂黑）
            for y in 200..<248 {
                for x in 10..<58 { pixels[y * width + x] = 0 }
            }
        })
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.outcome == .moved(rows: 120), "\(report)")
        #expect(report.residual < 3, "动画块应被截尾丢掉：\(report)")
    }

    /// 同样的动画出现在「画面没动」时：按块截尾后仍应认出没有变化。
    @Test func heavyLocalAnimationStillCountsAsUnchanged() throws {
        let page = makePage(rows: 1_000, seed: 59)
        let reference = try #require(frame(startRow: 100, page: page))
        let animated = exactFrame(page, startRow: 100).withAnimationBanner()
        #expect(stitcher.looksUnchanged(reference: reference, currentExact: animated))
        let current = try #require(stitcher.makeFrame(work: workFrame(animated), exact: animated))
        #expect(stitcher.match(reference: reference, current: current).outcome == .unchanged)
    }

    /// 飞书的真实失误：周期 240 行的页面上滚 150 行，「向上 90 行」和「向下 150 行」
    /// 两种解释都逐像素成立，而「向上 90」能凑到更多配对（参考帧顶部 150 行都只露
    /// 出它的那一份），按「人多的组说了算」就拼错了。
    @Test func periodicPageReproducesTheFeishuMisStitchWithoutAPrior() throws {
        let page = makePeriodicPage(rows: 1_400, period: 240, seed: 29)
        let reference = try #require(frame(startRow: 0, page: page))
        let current = try #require(frame(startRow: 150, page: page))
        let report = stitcher.match(reference: reference, current: current)
        let aliased = report.candidates.first { $0.rows == -45 }  // 工作尺度：-90 行 ÷ 2
        let truthful = report.candidates.first { $0.rows == 75 }   // 工作尺度：150 行 ÷ 2
        #expect(aliased != nil, "周期页面应同时出现两种解释：\(report)")
        #expect(truthful != nil)
        #expect((aliased?.matches ?? 0) > (truthful?.matches ?? 0), "假位移应拿到更多配对：\(report)")
        #expect(report.outcome == .moved(rows: -90), "没有先验时重演飞书的拼错：\(report)")
    }

    @Test func periodicPageWithPriorPicksTheCommandedDisplacement() throws {
        let page = makePeriodicPage(rows: 1_400, period: 240, seed: 29)
        let reference = try #require(frame(startRow: 0, page: page))
        let current = try #require(frame(startRow: 150, page: page))
        let report = stitcher.match(reference: reference, current: current, expectedRows: 150)
        #expect(report.outcome == .moved(rows: 150), "自动滚动知道步长，就该按步长选：\(report)")
    }

    /// 选区里带进了页面的固定顶栏（实测：页面放大到 200% 后选区上沿压到了顶栏）。
    /// 顶栏在两帧里位置不变，「位移 0」的候选配对不少、参与打分的块也多，但画面
    /// 根本对不上（60 分）；真位移那一侧大部分是渐变空白块，有内容的块不到四分之一。
    /// 旧规则只数「有内容的块够不够多」，把这个对不上的候选当成证据充足，整页判成
    /// 没滚动、自动滚动停摆。对不上画面的候选不能凭块多胜出。
    @Test func fixedHeaderInsideTheFrameDoesNotHideTheScroll() throws {
        let page = makeZoomedPage(rows: 2_400, seed: 11)
        let reference = try #require(zoomedFrame(startRow: 0, page: page))
        let current = try #require(zoomedFrame(startRow: 100, page: page))
        let report = stitcher.match(reference: reference, current: current, expectedRows: 100)
        #expect(report.outcome == .moved(rows: 100))
        let stationary = try #require(report.candidates.first { abs($0.rows) <= 1 }, "候选：\(report.candidates)")
        // 这条用例的前提：固定栏真的凑出了一个够格参选的「没动」候选。
        #expect(stationary.residual >= 0, "「没动」候选要参与复核：\(report.candidates)")
        #expect(stationary.matches >= 8, "固定栏的配对要够门槛：\(report.candidates)")
        #expect(stationary.residual > 18, "「没动」的画面对不上：\(report.candidates)")
        let truth = try #require(report.candidates.first { abs($0.rows - 100) <= 1 }, "候选：\(report.candidates)")
        #expect(truth.informativeTiles >= 16, "真位移要有足够证据：\(report.candidates)")
    }

    @Test func blankPageHasNothingToMatch() throws {
        let page = [UInt8](repeating: 255, count: 1_000 * width)
        let reference = try #require(frame(startRow: 0, page: page))
        let current = try #require(frame(startRow: 100, page: page))
        #expect(reference.keypointCount == 0)
        #expect(stitcher.match(reference: reference, current: current).outcome == .insufficient)
    }

    /// 剩余重叠太少时内核不下结论（交给上层按失配重试 / 减小步长）。
    @Test(arguments: [385, 392])
    func jumpLeavingAlmostNoOverlapIsNotTrusted(rows: Int) throws {
        let page = makePage(rows: 1_400, seed: 31)
        let reference = try #require(frame(startRow: 0, page: page))
        let current = try #require(frame(startRow: rows, page: page))
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.rows == nil, "几乎不重叠就不能拼：\(report)")
    }

    /// 跳出参考帧里「可能配上」的范围：这个合成页面在 400 行高的帧里只剩约 50 行
    /// 重叠，能配上的对子凑不够最少人数。
    @Test func jumpWiderThanTheSelectableOverlapIsNotTrusted() throws {
        let page = makePage(rows: 1_400, seed: 31)
        let reference = try #require(frame(startRow: 0, page: page))
        let current = try #require(frame(startRow: 340, page: page))
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.outcome == .insufficient, "\(report)")
    }

    @Test func verticalStretchIsNotTrustedAsTranslation() throws {
        let page = makePage(rows: 1_400, seed: 37)
        let reference = try #require(frame(startRow: 0, page: page))
        // 当前帧被竖向拉长 6%：每个位置的位移都不一样，不是一个平移。
        let stretched = exactFrame(page, startRow: 40).verticallyStretched(by: 1.06)
        let current = try #require(stitcher.makeFrame(work: workFrame(stretched), exact: stretched))
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.rows == nil, "缩放不是平移：\(report)")
    }

    @Test func framesOfDifferentSizesFail() throws {
        let page = makePage(rows: 1_400, seed: 41)
        let reference = try #require(frame(startRow: 0, page: page))
        let exact = exactFrame(page, startRow: 100)
        let narrowWidth = exact.width - 8
        let narrow = ScrollGrayFrame(
            pixels: [UInt8](exact.pixels.prefix(narrowWidth * exact.height)),
            width: narrowWidth, height: exact.height)
        let current = try #require(stitcher.makeFrame(work: workFrame(exact), exact: narrow))
        #expect(stitcher.match(reference: reference, current: current).outcome == .failed)
    }

    /// 正式链路：直接吃 CGImage，内部自己缩小（720 宽）和抽样列（每 4 列取 1 列）。
    @Test func acceptsCGImagesThroughTheProductionPath() throws {
        let pageWidth = 1_200
        let pageHeight = 1_800
        var page = [UInt8](repeating: 255, count: pageWidth * pageHeight)
        var generator = Generator(state: 43)
        var y = 20
        while y < pageHeight - 40 {
            let lineHeight = generator.integer(in: 10...22)
            var x = 30
            while x < pageWidth - 60 {
                let glyphWidth = generator.integer(in: 3...14)
                let shade = UInt8(truncatingIfNeeded: generator.integer(in: 0...140))
                for gy in 0..<lineHeight {
                    for gx in 0..<glyphWidth where x + gx < pageWidth {
                        page[(y + gy) * pageWidth + x + gx] = shade
                    }
                }
                x += glyphWidth + generator.integer(in: 2...6)
            }
            y += lineHeight + generator.integer(in: 8...14)
        }
        let bitmap = try #require(CGDataProvider(data: Data(page) as CFData))
        let image = try #require(CGImage(
            width: pageWidth, height: pageHeight, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: pageWidth, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: bitmap, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let frameHeight = 700
        let referenceImage = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: pageWidth, height: frameHeight)))
        let currentImage = try #require(image.cropping(to: CGRect(x: 0, y: 300, width: pageWidth, height: frameHeight)))
        let reference = try #require(stitcher.makeFrame(from: referenceImage))
        let current = try #require(stitcher.makeFrame(from: currentImage))
        #expect(reference.keypointCount > 100, "真实链路里应找得到足够特征点：\(reference.keypointCount)")
        let report = stitcher.match(reference: reference, current: current)
        #expect(report.outcome == .moved(rows: 300), "\(report)")
    }
}

private extension ScrollFeatureStitcherTests {

    /// 放大版页面（模拟 200% 缩放 / Retina）：大标题、几行字、大片渐变空白，每 600 行一屏。
    /// 页面本身不含固定栏——固定栏是每一帧叠在最上面的，见 `zoomedFrame`。
    func makeZoomedPage(rows: Int, seed: UInt64) -> [UInt8] {
        var page = [UInt8](repeating: 255, count: rows * width)
        var generator = Generator(state: seed)
        for base in stride(from: 0, to: rows - 600, by: 600) {
            drawGlyphs(into: &page, rows: base + 66..<base + 108, widths: 18...46, shades: 20...60, gaps: 4...9, generator: &generator)
            for line in [164, 180] {
                drawGlyphs(into: &page, rows: base + line..<base + line + 12, widths: 4...10, shades: 0...90, gaps: 1...3, generator: &generator)
            }
            for row in base + 240..<base + 520 {
                let shade = UInt8(245 - (row - base - 240) / 14)
                for x in 0..<width { page[row * width + x] = shade }
            }
        }
        return page
    }

    /// 在页面的某些行上从左到右画一排「字」。
    func drawGlyphs(
        into page: inout [UInt8], rows: Range<Int>, widths: ClosedRange<Int>, shades: ClosedRange<Int>,
        gaps: ClosedRange<Int>, generator: inout Generator
    ) {
        var x = 24
        while x < width - 24 {
            let glyphWidth = min(widths.lowerBound + generator.integer(in: 0...(widths.count - 1)), width - 24 - x)
            let shade = UInt8(truncatingIfNeeded: generator.integer(in: shades))
            for row in rows {
                for column in x..<x + glyphWidth { page[row * width + column] = shade }
            }
            x += glyphWidth + generator.integer(in: gaps)
        }
    }

    /// 放大版页面的一帧（工作尺度 = 全分辨率），最上面 60 行是深色固定栏，
    /// 栏里的白字在第 20–30 行，和每一帧的位置都一样。
    func zoomedFrame(startRow: Int, page: [UInt8]) -> ScrollFeatureStitcher.Frame? {
        var buffer = exactFrame(page, startRow: startRow).pixels
        var generator = Generator(state: 99)
        for row in 0..<60 {
            for column in 0..<width { buffer[row * width + column] = 40 }
        }
        var x = 8
        while x < width - 8 {
            let glyphWidth = min(4 + generator.integer(in: 0...4), width - 8 - x)
            for row in 20..<30 {
                for column in x..<x + glyphWidth { buffer[row * width + column] = 250 }
            }
            x += glyphWidth + 1 + generator.integer(in: 0...2)
        }
        let pixels = ScrollGrayFrame(pixels: buffer, width: width, height: frameHeight)
        return stitcher.makeFrame(work: pixels, exact: pixels)
    }
}

private extension ScrollGrayFrame {
    /// 右侧近一半宽度、96 行的轮播横幅翻转成反色（模拟轮播换图），左侧一个方块涂黑（模拟闪烁）。
    func withAnimationBanner() -> ScrollGrayFrame {
        var pixels = self.pixels
        for y in 150..<246 {
            for x in width / 2..<width { pixels[y * width + x] = 255 - pixels[y * width + x] }
        }
        for y in 110..<174 {
            for x in 10..<74 { pixels[y * width + x] = 0 }
        }
        return ScrollGrayFrame(pixels: pixels, width: width, height: height)
    }

    /// 在指定行、列范围内涂黑（模拟闪烁的光标）。
    func withCaret(rows: Range<Int>, columns: Range<Int>) -> ScrollGrayFrame {
        var pixels = self.pixels
        for y in rows {
            for x in columns { pixels[y * width + x] = 0 }
        }
        return ScrollGrayFrame(pixels: pixels, width: width, height: height)
    }

    /// 竖向最近邻拉伸（每行内容向下摊开 `factor` 倍），再裁回原来的行数（帧的尺寸不能变）。
    func verticallyStretched(by factor: Double) -> ScrollGrayFrame {
        var pixels = [UInt8](repeating: 255, count: width * height)
        for y in 0..<height {
            let source = min(height - 1, Int(Double(y) / factor))
            for x in 0..<width { pixels[y * width + x] = self.pixels[source * width + x] }
        }
        return ScrollGrayFrame(pixels: pixels, width: width, height: height)
    }
}
