import AppKit
import Accelerate

/// 马赛克 / 模糊的算法本体（飞书同款）。确认台、编辑器、成品烘焙三条路都走这里，出来的图永远一个样。
/// 坐标、尺寸一律用「像素」：targetRect、gridOrigin 以 source 的左上角为原点，y 向下。
enum AnnotationRedactionRenderer {

    /// 把 source 里 targetRect 那一块做成马赛克或模糊，返回和这一块一样大的图（行 0 是最上面一行）。
    /// - Parameters:
    ///   - density: 强度 0…1，就是飞书滑杆的百分比 ÷ 100
    ///   - pixelsPerPoint: source 里 1 点等于几个像素（飞书的尺寸都以点计）
    ///   - gridOrigin: 马赛克格子钉住的那个点。飞书的格子从图片左上角起排，不从选区起排。
    static func process(
        source: CGImage,
        tool: AnnotationTool,
        targetRect: CGRect,
        density: CGFloat,
        pixelsPerPoint: CGFloat,
        gridOrigin: CGPoint = .zero
    ) -> CGImage? {
        guard let buffer = PixelBuffer(image: source) else { return nil }
        let full = CGRect(x: 0, y: 0, width: buffer.width, height: buffer.height)
        let rect = wholePixelRect(targetRect).intersection(full)
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        let scale = (pixelsPerPoint.isFinite && pixelsPerPoint > 0) ? pixelsPerPoint : 1
        let width = Int(rect.width)
        let height = Int(rect.height)

        let pixels: [UInt8]
        switch tool {
        case .pixelate:
            guard let output = mosaic(buffer: buffer, rect: rect, density: density, pixelsPerPoint: scale, gridOrigin: gridOrigin) else {
                return nil
            }
            pixels = output
        case .blur:
            guard let output = blur(buffer: buffer, rect: rect, density: density, pixelsPerPoint: scale) else {
                return nil
            }
            pixels = output
        default:
            return nil
        }
        return makeImage(pixels, width: width, height: height, colorSpace: source.colorSpace)
    }

    /// 把一块区域的四条边落到整像素上：先归到离得最近的整数（差不到百万分之一才算），再向外取整。
    /// 归一化坐标乘回像素会带上小数尾巴（80 ÷ 700 × 700 = 80.00000000000001），直接取整会多占一行 / 一列——
    /// 飞书框选马赛克的样图上下沿就是这样比出来差了一行。三条出图路（成品、确认台、编辑器预览）都走这里。
    static func wholePixelRect(_ rect: CGRect) -> CGRect {
        func snapped(_ value: CGFloat) -> CGFloat {
            let nearest = value.rounded()
            return abs(value - nearest) < 1e-6 ? nearest : value
        }
        let minX = snapped(rect.minX), minY = snapped(rect.minY)
        let maxX = snapped(rect.maxX), maxY = snapped(rect.maxY)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).integral
    }

    // MARK: - 马赛克

    /// 飞书实测（2026-12-20，拿飞书的 8 张样图逐像素对出来的：笔画范围里 99.99 % 的像素一个不差）：
    /// - 块边长 = 4.5 + 0.3 × 百分比（点），四舍五入到整点（0 % → 5，25 % → 12，50 % → 20，75 % → 27，99 % → 34，100 % → 35）
    /// - 每格的颜色 = 原图里对应那一块（从图片左上角起、按块边长切）的「平方平均再开根号」：每个像素的 0–255 值平方、
    ///   按行一个个加下去（单精度小数）、除以像素个数、开根号、只舍不入（不是四舍五入）。
    ///   贴着图片右边、下边的最后一列 / 行格子往往不满一格，有几个像素就算几个
    /// - 出图 = 先把每格铺成大方块，再横着放大一遍、竖着放大一遍（飞书把马赛克层做得比图大 16 点再拉回来）。
    ///   每个输出像素看方块图上前后各 3 个位置（Lanczos3 插值），权重先归成加起来等于 1，再只保留 13 位（横）/
    ///   14 位（竖）二进制小数、四舍五入，凑整差的那一点补到权重最大的那个（横）/ 最后那个（竖）。
    ///   横向的结果只舍不入、按 0–255 的整数存下来（超出的部分砍掉），竖向的结果只舍不入。
    ///   权重都是「2 的多少次方分之一」，所以两遍放大全程用整数算，一点小数误差都没有。
    /// 笔刷多宽不归这里管（飞书手涂默认一笔 20 点宽），这里只负责「给一块区域出马赛克」。
    private static func mosaic(
        buffer: PixelBuffer,
        rect: CGRect,
        density: CGFloat,
        pixelsPerPoint ppp: CGFloat,
        gridOrigin: CGPoint
    ) -> [UInt8]? {
        let outWidth = Int(rect.width)
        let outHeight = Int(rect.height)
        // 马赛克所依据的「那张图」：从格子锚点起，到 source 的右下角
        let originX = Int(gridOrigin.x.rounded())
        let originY = Int(gridOrigin.y.rounded())
        let imageWidth = buffer.width - originX
        let imageHeight = buffer.height - originY
        guard imageWidth > 0, imageHeight > 0 else { return nil }
        let block = max(1, Int(AnnotationRedactionStrength.mosaicBlockSize(density: density, pixelsPerPoint: ppp).rounded()))
        let columns = (imageWidth + block - 1) / block
        let rows = (imageHeight + block - 1) / block
        let scaleX = (Double(imageWidth) + 16 * Double(ppp)) / Double(imageWidth)
        let scaleY = (Double(imageHeight) + 16 * Double(ppp)) / Double(imageHeight)
        // 横、竖两遍放大各保留多少位二进制小数（飞书两边不一样）
        let bitsX = 13
        let bitsY = 14

        // 每个输出像素在「方块图」里看哪 6 个位置、各占多少权重（权重存成「2 的 bits 次方分之几」的整数）
        /// - Parameter start: 这一行（列）的第一个像素相对格子锚点的位置
        func taps(count: Int, start: Int, scale: Double, limit: Int, bits: Int, remainderOnLargest: Bool) -> (position: [Int32], weight: [Int]) {
            var position = [Int32](repeating: 0, count: count * 6)
            var weight = [Int](repeating: 0, count: count * 6)
            let one = 1 << bits
            for j in 0..<count {
                let u = (Double(start + j) + 0.5) / scale - 0.5      // 方块图里的位置（像素），相对格子锚点
                let base = Int(floor(u))
                var raw = [Double](repeating: 0, count: 6)
                var total = 0.0
                for tap in 0..<6 {
                    raw[tap] = lanczos3Weight(u - Double(base + tap - 2))
                    total += raw[tap]
                }
                var sum = 0
                var largest = 0
                for tap in 0..<6 {
                    weight[j * 6 + tap] = Int((raw[tap] / total * Double(one)).rounded(.toNearestOrEven))
                    sum += weight[j * 6 + tap]
                    if raw[tap] > raw[largest] { largest = tap }
                }
                weight[j * 6 + (remainderOnLargest ? largest : 5)] += one - sum
                for tap in 0..<6 {
                    position[j * 6 + tap] = Int32(min(max(base + tap - 2, 0), limit - 1))
                }
            }
            return (position, weight)
        }
        let (positionX, weightX) = taps(count: outWidth, start: Int(rect.minX) - originX, scale: scaleX, limit: imageWidth, bits: bitsX, remainderOnLargest: true)
        let (positionY, weightY) = taps(count: outHeight, start: Int(rect.minY) - originY, scale: scaleY, limit: imageHeight, bits: bitsY, remainderOnLargest: false)

        // 方块图上的位置落在哪一格；再圈出这次要算的格子范围
        var columnOf = [Int32](repeating: 0, count: outWidth * 6)
        var rowOf = [Int32](repeating: 0, count: outHeight * 6)
        var firstColumn = columns - 1
        var lastColumn = 0
        var firstRow = rows - 1
        var lastRow = 0
        for i in 0..<outWidth * 6 {
            columnOf[i] = Int32(min(Int(positionX[i]) / block, columns - 1))
            firstColumn = min(firstColumn, Int(columnOf[i]))
            lastColumn = max(lastColumn, Int(columnOf[i]))
        }
        for i in 0..<outHeight * 6 {
            rowOf[i] = Int32(min(Int(positionY[i]) / block, rows - 1))
            firstRow = min(firstRow, Int(rowOf[i]))
            lastRow = max(lastRow, Int(rowOf[i]))
        }
        let neededColumns = lastColumn - firstColumn + 1
        let neededRows = lastRow - firstRow + 1

        // 一格的采样范围：整像素、夹在图内；整格都在图外时贴着图边取 1 列 / 1 行
        func span(_ start: Int, limit: Int) -> (Int, Int) {
            let a = min(max(start, 0), limit)
            let b = min(max(start + block, 0), limit)
            if b > a { return (a, b) }
            return a >= limit ? (limit - 1, limit) : (a, a + 1)
        }
        let bytes = buffer.bytes
        let bytesPerRow = buffer.bytesPerRow
        let offsets = buffer.offsets
        var cells = [UInt8](repeating: 0, count: neededRows * neededColumns * 4)
        cells.withUnsafeMutableBufferPointer { cell in
            for row in firstRow...lastRow {
                let (y0, y1) = span(originY + row * block, limit: buffer.height)
                for column in firstColumn...lastColumn {
                    let (x0, x1) = span(originX + column * block, limit: buffer.width)
                    var red: Float = 0
                    var green: Float = 0
                    var blue: Float = 0
                    var alpha: Float = 0
                    for y in y0..<y1 {
                        var p = y * bytesPerRow + x0 * 4
                        for _ in x0..<x1 {
                            let r = Float(bytes.load(fromByteOffset: p + offsets.r, as: UInt8.self))
                            let g = Float(bytes.load(fromByteOffset: p + offsets.g, as: UInt8.self))
                            let b = Float(bytes.load(fromByteOffset: p + offsets.b, as: UInt8.self))
                            red += r * r
                            green += g * g
                            blue += b * b
                            alpha += Float(bytes.load(fromByteOffset: p + offsets.a, as: UInt8.self))
                            p += 4
                        }
                    }
                    let count = Float((x1 - x0) * (y1 - y0))
                    let index = ((row - firstRow) * neededColumns + (column - firstColumn)) * 4
                    cell[index] = UInt8(clamping: Int((sqrtf(red / count)).rounded(.down)))
                    cell[index + 1] = UInt8(clamping: Int((sqrtf(green / count)).rounded(.down)))
                    cell[index + 2] = UInt8(clamping: Int((sqrtf(blue / count)).rounded(.down)))
                    // 透明度取平均、只入不舍（全不透明的图不能冒出 254）
                    cell[index + 3] = UInt8(clamping: Int((alpha / count).rounded(.up)))
                }
            }
        }

        // 第一遍：横着插，每一格行都插成 outWidth 宽；结果只舍不入，按 0–255 的整数存下来
        var horizontal = [UInt8](repeating: 0, count: neededRows * outWidth * 4)
        cells.withUnsafeBufferPointer { cell in
            horizontal.withUnsafeMutableBufferPointer { mid in
                for r in 0..<neededRows {
                    let rowBase = r * neededColumns
                    let midBase = r * outWidth * 4
                    for x in 0..<outWidth {
                        let t = x * 6
                        var sum0 = 0
                        var sum1 = 0
                        var sum2 = 0
                        var sum3 = 0
                        for tap in 0..<6 {
                            let c = (rowBase + Int(columnOf[t + tap]) - firstColumn) * 4
                            let w = weightX[t + tap]
                            sum0 += w * Int(cell[c])
                            sum1 += w * Int(cell[c + 1])
                            sum2 += w * Int(cell[c + 2])
                            sum3 += w * Int(cell[c + 3])
                        }
                        // 「除以 2 的 bitsX 次方、只舍不入」就是对负数也往下取整的移位；负数和超过 255 的都夹回 0–255
                        mid[midBase + x * 4] = UInt8(clamping: sum0 >> bitsX)
                        mid[midBase + x * 4 + 1] = UInt8(clamping: sum1 >> bitsX)
                        mid[midBase + x * 4 + 2] = UInt8(clamping: sum2 >> bitsX)
                        mid[midBase + x * 4 + 3] = UInt8(clamping: sum3 >> bitsX)
                    }
                }
            }
        }

        // 第二遍：竖着插，只舍不入
        var pixels = [UInt8](repeating: 255, count: outWidth * outHeight * 4)
        horizontal.withUnsafeBufferPointer { mid in
            pixels.withUnsafeMutableBufferPointer { out in
                var bases = [Int](repeating: 0, count: outHeight * 6)
                for i in 0..<outHeight * 6 {
                    bases[i] = (Int(rowOf[i]) - firstRow) * outWidth * 4
                }
                for y in 0..<outHeight {
                    let t = y * 6
                    for x in 0..<outWidth {
                        let o = (y * outWidth + x) * 4
                        for channel in 0..<4 {
                            var value = 0
                            for tap in 0..<6 {
                                value += weightY[t + tap] * Int(mid[bases[t + tap] + x * 4 + channel])
                            }
                            out[o + channel] = UInt8(clamping: value >> bitsY)
                        }
                    }
                }
            }
        }
        return pixels
    }

    // MARK: - 模糊

    /// 飞书实测：高斯模糊，σ = 4.5 + 0.30 × 百分比（点：25 % → 12，50 % → 19.5，99 % → 34.2），
    /// 直接在图片的像素值上算（不在线性光里算）。飞书成片里模糊那一层整体偏了 16 像素，那是它的毛病，这里不学。
    private static func blur(
        buffer: PixelBuffer,
        rect: CGRect,
        density: CGFloat,
        pixelsPerPoint ppp: CGFloat
    ) -> [UInt8]? {
        let outWidth = Int(rect.width)
        let outHeight = Int(rect.height)
        let sigma = AnnotationRedactionStrength.blurSigma(density: density, pixelsPerPoint: ppp)
        guard sigma.isFinite, sigma > 0.25 else { return copyRegion(buffer, rect) }

        // 大半径先按整数倍缩小、模糊、再放大：σ ÷ 步长 仍在 8 以上，和直接算的差不到 1 %
        let step = max(1, Int(sigma / 8))
        let smallSigma = sigma / CGFloat(step)
        let half = max(1, Int(ceil(smallSigma * 3.5)))
        let margin = half * step
        let full = CGRect(x: 0, y: 0, width: buffer.width, height: buffer.height)
        let padded = rect.insetBy(dx: -CGFloat(margin), dy: -CGFloat(margin)).intersection(full)
        let resultWidth = max(1, Int(ceil(padded.width / CGFloat(step))))
        let resultHeight = max(1, Int(ceil(padded.height / CGFloat(step))))
        let smallWidth = resultWidth + 2 * half
        let smallHeight = resultHeight + 2 * half
        let originX = padded.minX - CGFloat(margin)
        let originY = padded.minY - CGFloat(margin)
        let invCount = 1 / Float(step * step)

        var planes = [Float](repeating: 0, count: smallWidth * smallHeight * 4)
        planes.withUnsafeMutableBufferPointer { plane in
            for channel in 0..<4 {
                let offset = buffer.offsetForChannel(channel)
                let planeBase = channel * smallWidth * smallHeight
                for j in 0..<smallHeight {
                    let rowBase = planeBase + j * smallWidth
                    for i in 0..<smallWidth {
                        var total: Float = 0
                        for dy in 0..<step {
                            let sy = min(max(Int(originY) + j * step + dy, 0), buffer.height - 1)
                            let row = sy * buffer.bytesPerRow
                            for dx in 0..<step {
                                let sx = min(max(Int(originX) + i * step + dx, 0), buffer.width - 1)
                                total += Float(buffer.bytes.load(fromByteOffset: row + sx * 4 + offset, as: UInt8.self))
                            }
                        }
                        plane[rowBase + i] = total * invCount
                    }
                }
            }
        }

        let kernel = gaussianKernel(sigma: smallSigma, half: half)
        var horizontal = [Float](repeating: 0, count: resultWidth * smallHeight * 4)
        var output = [Float](repeating: 0, count: resultWidth * resultHeight * 4)
        kernel.withUnsafeBufferPointer { k in
            planes.withUnsafeBufferPointer { source in
                horizontal.withUnsafeMutableBufferPointer { mid in
                    output.withUnsafeMutableBufferPointer { out in
                        for channel in 0..<4 {
                            for j in 0..<smallHeight {
                                vDSP_conv(
                                    source.baseAddress! + (channel * smallHeight + j) * smallWidth, 1,
                                    k.baseAddress!, 1,
                                    mid.baseAddress! + (channel * smallHeight + j) * resultWidth, 1,
                                    vDSP_Length(resultWidth),
                                    vDSP_Length(kernel.count)
                                )
                            }
                            for i in 0..<resultWidth {
                                vDSP_conv(
                                    mid.baseAddress! + channel * smallHeight * resultWidth + i, resultWidth,
                                    k.baseAddress!, 1,
                                    out.baseAddress! + channel * resultHeight * resultWidth + i, resultWidth,
                                    vDSP_Length(resultHeight),
                                    vDSP_Length(kernel.count)
                                )
                            }
                        }
                    }
                }
            }
        }

        // 放大回原尺寸（双线性），只写目标块
        var pixels = [UInt8](repeating: 255, count: outWidth * outHeight * 4)
        output.withUnsafeBufferPointer { source in
            pixels.withUnsafeMutableBufferPointer { out in
                for y in 0..<outHeight {
                    let fy = (rect.minY + CGFloat(y) + 0.5 - padded.minY) / CGFloat(step) - 0.5
                    let j0 = min(max(Int(floor(fy)), 0), resultHeight - 1)
                    let j1 = min(j0 + 1, resultHeight - 1)
                    let ty = Float(min(max(fy - CGFloat(j0), 0), 1))
                    for x in 0..<outWidth {
                        let fx = (rect.minX + CGFloat(x) + 0.5 - padded.minX) / CGFloat(step) - 0.5
                        let i0 = min(max(Int(floor(fx)), 0), resultWidth - 1)
                        let i1 = min(i0 + 1, resultWidth - 1)
                        let tx = Float(min(max(fx - CGFloat(i0), 0), 1))
                        let o = (y * outWidth + x) * 4
                        for channel in 0..<4 {
                            let base = channel * resultWidth * resultHeight
                            let top = source[base + j0 * resultWidth + i0] * (1 - tx)
                                + source[base + j0 * resultWidth + i1] * tx
                            let bottom = source[base + j1 * resultWidth + i0] * (1 - tx)
                                + source[base + j1 * resultWidth + i1] * tx
                            out[o + channel] = UInt8(clamping: Int((top * (1 - ty) + bottom * ty).rounded()))
                        }
                    }
                }
            }
        }
        return pixels
    }

    private static func copyRegion(_ buffer: PixelBuffer, _ rect: CGRect) -> [UInt8] {
        let width = Int(rect.width)
        let height = Int(rect.height)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let sy = min(max(Int(rect.minY) + y, 0), buffer.height - 1)
                for x in 0..<width {
                    let sx = min(max(Int(rect.minX) + x, 0), buffer.width - 1)
                    let p = sy * buffer.bytesPerRow + sx * 4
                    let o = (y * width + x) * 4
                    out[o] = buffer.bytes.load(fromByteOffset: p + buffer.offsets.r, as: UInt8.self)
                    out[o + 1] = buffer.bytes.load(fromByteOffset: p + buffer.offsets.g, as: UInt8.self)
                    out[o + 2] = buffer.bytes.load(fromByteOffset: p + buffer.offsets.b, as: UInt8.self)
                    out[o + 3] = buffer.bytes.load(fromByteOffset: p + buffer.offsets.a, as: UInt8.self)
                }
            }
        }
        return pixels
    }

    // MARK: - 小工具

    /// Lanczos3 插值在距离 t 处的权重：sinc(t) × sinc(t ÷ 3)，离得 3 个位置以外就是 0
    private static func lanczos3Weight(_ t: Double) -> Double {
        let a = abs(t)
        guard a < 3 else { return 0 }
        return sinc(t) * sinc(t / 3)
    }

    /// sinc(x) = sin(πx) ÷ (πx)，x = 0 时算 1
    private static func sinc(_ x: Double) -> Double {
        guard x != 0 else { return 1 }
        return sin(.pi * x) / (.pi * x)
    }

    private static func gaussianKernel(sigma: CGFloat, half: Int) -> [Float] {
        var values = [Float](repeating: 0, count: 2 * half + 1)
        var total: Float = 0
        let denominator = 2 * Float(sigma) * Float(sigma)
        for i in -half...half {
            let x = Float(i)
            let value = exp(-(x * x) / denominator)
            values[i + half] = value
            total += value
        }
        for i in values.indices {
            values[i] /= total
        }
        return values
    }

    private static func makeImage(_ pixels: [UInt8], width: Int, height: Int, colorSpace: CGColorSpace?) -> CGImage? {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data),
              let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// 直接读 CGImage 的像素字节；遇到读不了的格式才先画一份 RGBA 出来。
private struct PixelBuffer {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    /// R、G、B、A（预乘过的）各是每个像素 4 个字节里的第几个
    let offsets: (r: Int, g: Int, b: Int, a: Int)
    let bytes: UnsafeRawPointer
    let storage: BufferStorage

    func offsetForChannel(_ channel: Int) -> Int {
        [offsets.r, offsets.g, offsets.b, offsets.a][channel]
    }

    init?(image: CGImage) {
        width = image.width
        height = image.height
        guard width > 0, height > 0 else { return nil }

        // 常见的 32 位格式直接按字节读；字节顺序按 Quartz 的规矩：大端（默认）时第一个字节是最高位那个通道
        if image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.bytesPerRow >= width * 4,
           let data = image.dataProvider?.data {
            let little = image.bitmapInfo.contains(.byteOrder32Little)
            var channelOffsets: (Int, Int, Int, Int)?
            switch image.alphaInfo {
            case .premultipliedLast, .last, .noneSkipLast:
                channelOffsets = little ? (3, 2, 1, 0) : (0, 1, 2, 3)
            case .premultipliedFirst, .first, .noneSkipFirst:
                channelOffsets = little ? (2, 1, 0, 3) : (1, 2, 3, 0)
            default:
                channelOffsets = nil
            }
            let needed = image.bytesPerRow * (height - 1) + width * 4
            if let channelOffsets, CFDataGetLength(data) >= needed, let pointer = CFDataGetBytePtr(data) {
                offsets = channelOffsets
                bytesPerRow = image.bytesPerRow
                bytes = UnsafeRawPointer(pointer)
                storage = BufferStorage(data: data)
                return
            }
        }

        // 其它格式：画进一张 RGBA 的位图
        offsets = (0, 1, 2, 3)
        let bytesPerRow = width * 4
        let length = bytesPerRow * height
        let allocated = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 16)
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big)
        guard let context = CGContext(
            data: allocated,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            allocated.deallocate()
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        self.bytesPerRow = bytesPerRow
        bytes = UnsafeRawPointer(allocated)
        storage = BufferStorage(allocated: allocated)
    }
}

/// 替 PixelBuffer 攥着那块像素内存，直到没人用了才放。
private final class BufferStorage {
    private let allocated: UnsafeMutableRawPointer?
    private let data: CFData?

    init(data: CFData) {
        allocated = nil
        self.data = data
    }

    init(allocated: UnsafeMutableRawPointer) {
        self.allocated = allocated
        data = nil
    }

    deinit {
        allocated?.deallocate()
    }
}
