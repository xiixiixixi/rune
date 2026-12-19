import Foundation

// MARK: - 颜色直方图

/// 颜色直方图：每个通道记 5 位（共 32768 个格子），同时累计每个格子里的真实颜色总和。
/// 后面建色表时用的是这些精确总和，所以色表里的颜色是准确的 8 位值，不是格子的近似值。
struct GIFColorHistogram {
    private var counts = [UInt32](repeating: 0, count: 1 << 15)
    private var redSums = [UInt64](repeating: 0, count: 1 << 15)
    private var greenSums = [UInt64](repeating: 0, count: 1 << 15)
    private var blueSums = [UInt64](repeating: 0, count: 1 << 15)

    /// 出现过多少种不同的颜色（按格子算）
    private(set) var distinct = 0

    mutating func add(red: UInt8, green: UInt8, blue: UInt8) {
        let key = GIFPalette.key(red: Int(red), green: Int(green), blue: Int(blue))
        if counts[key] == 0 { distinct += 1 }
        counts[key] += 1
        redSums[key] += UInt64(red)
        greenSums[key] += UInt64(green)
        blueSums[key] += UInt64(blue)
    }

    /// 所有出现过的格子：出现次数、加权平均色
    var bins: [GIFPalette.Bin] {
        var result: [GIFPalette.Bin] = []
        result.reserveCapacity(distinct)
        for key in 0..<counts.count where counts[key] > 0 {
            let count = Double(counts[key])
            result.append((
                counts[key],
                Double(redSums[key]) / count,
                Double(greenSums[key]) / count,
                Double(blueSums[key]) / count
            ))
        }
        return result
    }
}

// MARK: - 色表

/// 建色表（对应飞书引擎里 FFmpeg 的 palettegen 一步）。
enum GIFPalette {
    /// GIF 的一张色表最多 256 格；留一格给「透明」，所以颜色最多 255 种。
    static let maximumColors = 255

    typealias Bin = (count: UInt32, red: Double, green: Double, blue: Double)

    struct Color: Equatable {
        var red: UInt8
        var green: UInt8
        var blue: UInt8

        init(red: Double, green: Double, blue: Double) {
            self.red = UInt8(min(255, max(0, red.rounded())))
            self.green = UInt8(min(255, max(0, green.rounded())))
            self.blue = UInt8(min(255, max(0, blue.rounded())))
        }
    }

    /// 直方图的格子编号（每通道取高 5 位）
    static func key(red: Int, green: Int, blue: Int) -> Int {
        (red >> 3) << 10 | (green >> 3) << 5 | (blue >> 3)
    }

    /// 颜色不到上限时原样保留（这时映射是精确的，不需要抖动）；
    /// 超过就用中位切分：按出现次数加权，把颜色空间切成 `maximumColors` 块，每块取加权平均色。
    static func build(from histogram: GIFColorHistogram) -> [Color] {
        let observed = histogram.bins
        if observed.count <= maximumColors {
            return observed.map { Color(red: $0.red, green: $0.green, blue: $0.blue) }
        }

        struct Box {
            var start: Int
            var end: Int
            var weight: Double
            var redRange: Double
            var greenRange: Double
            var blueRange: Double
        }

        func describe(_ bins: [Bin], _ start: Int, _ end: Int) -> Box {
            var weight = 0.0
            var low = (bins[start].red, bins[start].green, bins[start].blue)
            var high = low
            for index in start..<end {
                let bin = bins[index]
                weight += Double(bin.count)
                low.0 = min(low.0, bin.red)
                low.1 = min(low.1, bin.green)
                low.2 = min(low.2, bin.blue)
                high.0 = max(high.0, bin.red)
                high.1 = max(high.1, bin.green)
                high.2 = max(high.2, bin.blue)
            }
            return Box(
                start: start,
                end: end,
                weight: weight,
                redRange: high.0 - low.0,
                greenRange: high.1 - low.1,
                blueRange: high.2 - low.2
            )
        }

        var bins = observed
        var boxes = [describe(bins, 0, bins.count)]
        while boxes.count < maximumColors {
            // 先切像素最多的那一块：占画面最多的颜色优先拿到自己的色表格
            var choice = -1
            for candidate in boxes.indices {
                let box = boxes[candidate]
                guard box.end - box.start > 1,
                      box.redRange > 0 || box.greenRange > 0 || box.blueRange > 0 else { continue }
                if choice < 0 || box.weight > boxes[choice].weight { choice = candidate }
            }
            guard choice >= 0 else { break }
            let box = boxes.remove(at: choice)

            // 沿跨度最大的那个通道切，切在中位（两边像素数一样多）
            let channel: (Bin) -> Double
            if box.redRange >= box.greenRange && box.redRange >= box.blueRange {
                channel = \.red
            } else if box.greenRange >= box.blueRange {
                channel = \.green
            } else {
                channel = \.blue
            }
            bins[box.start..<box.end].sort { channel($0) < channel($1) }
            var consumed = 0.0
            var split = box.start
            for index in box.start..<(box.end - 1) {
                consumed += Double(bins[index].count)
                split = index + 1
                if consumed >= box.weight / 2 { break }
            }
            boxes.append(describe(bins, box.start, split))
            boxes.append(describe(bins, split, box.end))
        }

        var refined = boxes.map { box -> Color in
            var weight = 0.0
            var red = 0.0
            var green = 0.0
            var blue = 0.0
            for index in box.start..<box.end {
                let count = Double(bins[index].count)
                weight += count
                red += bins[index].red * count
                green += bins[index].green * count
                blue += bins[index].blue * count
            }
            return Color(red: red / weight, green: green / weight, blue: blue / weight)
        }

        // 再反复微调几轮：每个颜色格子归到离它最近的色表颜色，再按归属重新求平均。
        // 只切不调的话，有些块里混着几种色相，平均出来的颜色偏色（浅底色会发绿发紫）。
        for _ in 0..<6 {
            var weights = [Double](repeating: 0, count: refined.count)
            var reds = [Double](repeating: 0, count: refined.count)
            var greens = [Double](repeating: 0, count: refined.count)
            var blues = [Double](repeating: 0, count: refined.count)
            for bin in bins {
                var choice = 0
                var best = Double.infinity
                for (index, color) in refined.enumerated() {
                    let redDelta = bin.red - Double(color.red)
                    let greenDelta = bin.green - Double(color.green)
                    let blueDelta = bin.blue - Double(color.blue)
                    let distance = redDelta * redDelta + greenDelta * greenDelta + blueDelta * blueDelta
                    if distance < best {
                        best = distance
                        choice = index
                    }
                }
                let count = Double(bin.count)
                weights[choice] += count
                reds[choice] += bin.red * count
                greens[choice] += bin.green * count
                blues[choice] += bin.blue * count
            }
            var changed = false
            for index in refined.indices where weights[index] > 0 {
                let color = Color(red: reds[index] / weights[index], green: greens[index] / weights[index], blue: blues[index] / weights[index])
                if color != refined[index] {
                    refined[index] = color
                    changed = true
                }
            }
            if !changed { break }
        }
        return refined
    }
}

// MARK: - 抖动量化

/// 把一帧画面映射到色表（对应飞书引擎里 FFmpeg 的 paletteuse 一步）：
/// 每个像素找最接近的色表颜色，差值用 sierra2_4a 误差扩散摊给右邻和下一行。
///
/// 和上一帧颜色相同的像素直接沿用上一帧的结果——静止的区域不会因为抖动噪声
/// 一闪一闪，成片里这些像素也才能被记成「没变」，文件更小。
final class GIFQuantizer {
    private let palette: [GIFPalette.Color]
    /// 最近色缓存：按完整的 24 位颜色查，没算过的现算。
    /// 不能按粗一档（每通道 8 级）的颜色查：录屏画面大多是浅色，色表里相邻两色只差一两级，
    /// 同一档里不同像素的最近色并不相同，粗查会把白底整个映射到偏色的一格上。
    private var nearest = [Int16](repeating: -1, count: 1 << 24)

    /// 误差缓冲：当前行和下一行各一条，每格三个通道，左右各多留一格给 x-1 / x+1
    private var currentErrors: [Int32]
    private var nextErrors: [Int32]
    private let stride: Int

    init(palette: [GIFPalette.Color], width: Int) {
        self.palette = palette
        stride = (width + 2) * 3
        currentErrors = [Int32](repeating: 0, count: stride)
        nextErrors = [Int32](repeating: 0, count: stride)
    }

    /// - Parameters:
    ///   - pixels: BGRA 像素，行 0 是画面最上面一行
    ///   - previousSource: 上一帧每个像素的颜色（0x01RRGGBB；0 表示还没有上一帧），会被改成这一帧
    ///   - previousIndex: 上一帧每个像素的色表下标
    ///   - output: 本帧每个像素的色表下标
    func map(
        pixels: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        width: Int,
        height: Int,
        previousSource: UnsafeMutablePointer<UInt32>,
        previousIndex: UnsafePointer<UInt8>,
        output: UnsafeMutablePointer<UInt8>
    ) {
        // 上一帧最后几行摊下来的误差不要带进新的一帧
        for index in 0..<stride {
            currentErrors[index] = 0
            nextErrors[index] = 0
        }

        nearest.withUnsafeMutableBufferPointer { nearest in
            currentErrors.withUnsafeMutableBufferPointer { first in
                nextErrors.withUnsafeMutableBufferPointer { second in
                    var current = first
                    var next = second
                    for y in 0..<height {
                        let row = pixels + y * bytesPerRow
                        for x in 0..<width {
                            let offset = x * 4
                            let source = UInt32(1) << 24
                                | UInt32(row[offset + 2]) << 16
                                | UInt32(row[offset + 1]) << 8
                                | UInt32(row[offset])
                            let position = y * width + x
                            let slot = (x + 1) * 3
                            if previousSource[position] == source {
                                output[position] = previousIndex[position]
                                current[slot] = 0
                                current[slot + 1] = 0
                                current[slot + 2] = 0
                                continue
                            }

                            // 误差用 1/4 级做单位记（整数运算），分给右邻 2/4、下一行左下 1/4、正下 1/4，加起来正好是 1。
                            // 分出去的必须正好等于误差本身：多一点少一点，平坦区域里误差会越滚越大，成片上就是斜纹。
                            let red4 = min(1020, max(0, 4 * Int(row[offset + 2]) + Int(current[slot])))
                            let green4 = min(1020, max(0, 4 * Int(row[offset + 1]) + Int(current[slot + 1])))
                            let blue4 = min(1020, max(0, 4 * Int(row[offset]) + Int(current[slot + 2])))
                            let red = (red4 + 2) >> 2
                            let green = (green4 + 2) >> 2
                            let blue = (blue4 + 2) >> 2
                            let key = red << 16 | green << 8 | blue
                            var index = Int(nearest[key])
                            if index < 0 {
                                index = nearestIndex(red: red, green: green, blue: blue)
                                nearest[key] = Int16(index)
                            }
                            output[position] = UInt8(index)
                            previousSource[position] = source

                            let color = palette[index]
                            let redError = red4 - 4 * Int(color.red)
                            let greenError = green4 - 4 * Int(color.green)
                            let blueError = blue4 - 4 * Int(color.blue)
                            current[slot + 3] += Int32(redError / 2)
                            next[slot - 3] += Int32(redError / 4)
                            next[slot] += Int32(redError / 4)
                            current[slot + 4] += Int32(greenError / 2)
                            next[slot - 2] += Int32(greenError / 4)
                            next[slot + 1] += Int32(greenError / 4)
                            current[slot + 5] += Int32(blueError / 2)
                            next[slot - 1] += Int32(blueError / 4)
                            next[slot + 2] += Int32(blueError / 4)
                        }

                        // 换行：下一行的误差变成当前行，空出来的那条清零接着用
                        current.update(repeating: 0)
                        swap(&current, &next)
                    }
                }
            }
        }
    }

    /// 在色表里找最接近的颜色（三通道差值的平方和最小）
    private func nearestIndex(red: Int, green: Int, blue: Int) -> Int {
        var best = 0
        var bestDistance = Int.max
        for (index, color) in palette.enumerated() {
            let redDelta = red - Int(color.red)
            let greenDelta = green - Int(color.green)
            let blueDelta = blue - Int(color.blue)
            let distance = redDelta * redDelta + greenDelta * greenDelta + blueDelta * blueDelta
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        return best
    }
}

// MARK: - LZW 压缩

/// GIF 的 LZW 压缩：码长从「最小码长 + 1」起，字典满了发清空码重来；比特低位在前。
final class GIFLZWEncoder {
    let minCodeSize: Int
    private let clearCode: Int
    private let endCode: Int

    private var nextCode = 0
    private var codeSize = 0
    /// 字典：开放寻址哈希表，按「代」失效——重置字典只要把代数加一，不用清空整张表
    private var generation: UInt32 = 1
    private let slotMask = (1 << 15) - 1
    private var slotKey = [UInt32](repeating: 0, count: 1 << 15)
    private var slotGeneration = [UInt32](repeating: 0, count: 1 << 15)
    private var slotCode = [UInt16](repeating: 0, count: 1 << 15)
    private var bitBuffer: UInt64 = 0
    private var bitCount = 0
    private var output = [UInt8]()

    init(minCodeSize: Int) {
        let clamped = max(2, min(8, minCodeSize))
        self.minCodeSize = clamped
        clearCode = 1 << clamped
        endCode = clearCode + 1
    }

    /// 压缩一段像素下标，返回不带子块包装的字节流。
    func encode(_ pixels: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        output.removeAll(keepingCapacity: true)
        bitBuffer = 0
        bitCount = 0
        resetDictionary()
        emit(clearCode)

        guard let first = pixels.first else {
            emit(endCode)
            flush()
            return output
        }
        var prefix = Int(first)
        for symbol in pixels.dropFirst() {
            let key = UInt32(prefix << 8 | Int(symbol))
            let slot = probe(key)
            if slotGeneration[slot] == generation {
                prefix = Int(slotCode[slot])
                continue
            }
            emit(prefix)
            if nextCode < 4096 {
                slotKey[slot] = key
                slotGeneration[slot] = generation
                slotCode[slot] = UInt16(nextCode)
                nextCode += 1
                // 解码器每读一个码加一条字典项，条数到了当前码长的上限就换更长的码——这里保持同一步调
                if nextCode == (1 << codeSize) + 1, codeSize < 12 {
                    codeSize += 1
                }
            } else {
                emit(clearCode)
                resetDictionary()
            }
            prefix = Int(symbol)
        }
        emit(prefix)
        emit(endCode)
        flush()
        return output
    }

    private func resetDictionary() {
        generation &+= 1
        if generation == 0 {
            for index in 0..<slotGeneration.count {
                slotGeneration[index] = 0
            }
            generation = 1
        }
        nextCode = endCode + 1
        codeSize = minCodeSize + 1
    }

    /// 找到这个键所在的格子：已有就是这个键，没有就是第一个空格
    private func probe(_ key: UInt32) -> Int {
        var slot = Int((key &* 2_654_435_761) >> 17) & slotMask
        while slotGeneration[slot] == generation, slotKey[slot] != key {
            slot = (slot + 1) & slotMask
        }
        return slot
    }

    private func emit(_ code: Int) {
        bitBuffer |= UInt64(code) << bitCount
        bitCount += codeSize
        while bitCount >= 8 {
            output.append(UInt8(truncatingIfNeeded: bitBuffer))
            bitBuffer >>= 8
            bitCount -= 8
        }
    }

    private func flush() {
        if bitCount > 0 {
            output.append(UInt8(truncatingIfNeeded: bitBuffer))
            bitBuffer = 0
            bitCount = 0
        }
    }
}

// MARK: - 文件写出

/// 把一串 BGRA 帧写成 GIF 文件。用法分两遍：
/// 第一遍 `accumulate` 累计颜色直方图 → `preparePalette` 建色表 → 第二遍 `append` 逐帧写出 → `finish`。
final class GIFEncoder {
    let width: Int
    let height: Int
    private let frameRate: Int

    private var histogram = GIFColorHistogram()
    private var palette: [GIFPalette.Color] = []
    private var quantizer: GIFQuantizer?
    private var lzw: GIFLZWEncoder?
    /// 色表里留给「透明」的那一格（只在局部帧里用，指「这里沿用上一帧」）
    private var transparentIndex = 0

    /// 上一帧每个像素的颜色（0x01RRGGBB，0 = 还没有上一帧）和色表下标
    private var previousSource: [UInt32]
    private var previousIndices: [UInt8]
    private var frameIndices: [UInt8]
    private var patch: [UInt8]
    /// 第一遍里用：记上一帧的颜色，用来只统计变过的像素
    private var accumulationSource: [UInt32]
    private var framePosition = 0
    private var data = Data()
    private var isHeaderWritten = false

    init(width: Int, height: Int, frameRate: Int) {
        self.width = width
        self.height = height
        self.frameRate = max(1, frameRate)
        let count = max(1, width * height)
        previousSource = [UInt32](repeating: 0, count: count)
        previousIndices = [UInt8](repeating: 0, count: count)
        frameIndices = [UInt8](repeating: 0, count: count)
        accumulationSource = [UInt32](repeating: 0, count: count)
        patch = [UInt8](repeating: 0, count: count)
    }

    /// 第一遍：累计颜色直方图。和上一帧相同的像素不重复计（飞书引擎的 stats_mode=diff），
    /// 这样动起来的内容对色表更有发言权；第一帧全部计入。
    func accumulate(pixels: UnsafePointer<UInt8>, bytesPerRow: Int) {
        for y in 0..<height {
            let row = pixels + y * bytesPerRow
            for x in 0..<width {
                let offset = x * 4
                let source = UInt32(1) << 24
                    | UInt32(row[offset + 2]) << 16
                    | UInt32(row[offset + 1]) << 8
                    | UInt32(row[offset])
                let position = y * width + x
                if accumulationSource[position] == source { continue }
                accumulationSource[position] = source
                histogram.add(red: row[offset + 2], green: row[offset + 1], blue: row[offset])
            }
        }
    }

    /// 第一遍结束后调用：建色表、写文件头。返回色表里的颜色数。
    @discardableResult
    func preparePalette() -> Int {
        palette = GIFPalette.build(from: histogram)
        quantizer = GIFQuantizer(palette: palette, width: width)

        // 色表长度是 2 的整数次方，装得下「颜色 + 透明格」（下标最大是 transparentIndex）。
        // 位数要自己数：Swift 6.4 起 Int 的 bitWidth 固定返回 64，不能拿来数一个值的有效位。
        transparentIndex = palette.count
        var tableBits = 2
        while (1 << tableBits) <= transparentIndex {
            tableBits += 1
        }
        lzw = GIFLZWEncoder(minCodeSize: tableBits)

        data.append(contentsOf: Array("GIF89a".utf8))
        appendWord(width)
        appendWord(height)
        data.append(UInt8(0x80 | 0x70 | (tableBits - 1)))
        data.append(0)
        data.append(0)
        for index in 0..<(1 << tableBits) {
            if index < palette.count {
                data.append(contentsOf: [palette[index].red, palette[index].green, palette[index].blue])
            } else {
                data.append(contentsOf: [0, 0, 0])
            }
        }
        // 循环播放：NETSCAPE 扩展，循环次数 0 = 无限
        data.append(contentsOf: [0x21, 0xFF, 0x0B])
        data.append(contentsOf: Array("NETSCAPE2.0".utf8))
        data.append(contentsOf: [0x03, 0x01, 0x00, 0x00, 0x00])
        isHeaderWritten = true
        return palette.count
    }

    /// 第二遍：量化并写出一帧。帧的顺序必须和累计时一样。
    func append(pixels: UnsafePointer<UInt8>, bytesPerRow: Int) {
        guard isHeaderWritten, let quantizer, let lzw else { return }
        previousSource.withUnsafeMutableBufferPointer { previousSource in
            previousIndices.withUnsafeBufferPointer { previousIndices in
                frameIndices.withUnsafeMutableBufferPointer { frameIndices in
                    quantizer.map(
                        pixels: pixels,
                        bytesPerRow: bytesPerRow,
                        width: width,
                        height: height,
                        previousSource: previousSource.baseAddress!,
                        previousIndex: previousIndices.baseAddress!,
                        output: frameIndices.baseAddress!
                    )
                }
            }
        }

        var left = 0
        var top = 0
        var right = width
        var bottom = height
        let isPatch = framePosition > 0
        if isPatch {
            // 只存和上一帧不同的那块矩形，矩形里没变的像素标成透明
            var minimumX = width
            var minimumY = height
            var maximumX = -1
            var maximumY = -1
            for y in 0..<height {
                let rowStart = y * width
                guard frameIndices[rowStart..<(rowStart + width)] != previousIndices[rowStart..<(rowStart + width)] else {
                    continue
                }
                for x in 0..<width where frameIndices[rowStart + x] != previousIndices[rowStart + x] {
                    minimumX = min(minimumX, x)
                    maximumX = max(maximumX, x)
                    minimumY = min(minimumY, y)
                    maximumY = max(maximumY, y)
                }
            }
            if maximumX < 0 {
                // 画面完全没变：写一个看不见的 1×1 帧，只为占住这一帧该停的时间
                left = 0
                top = 0
                right = 1
                bottom = 1
                patch[0] = UInt8(transparentIndex)
            } else {
                left = minimumX
                top = minimumY
                right = maximumX + 1
                bottom = maximumY + 1
                var cursor = 0
                for y in top..<bottom {
                    for x in left..<right {
                        let position = y * width + x
                        patch[cursor] = frameIndices[position] != previousIndices[position]
                            ? frameIndices[position]
                            : UInt8(transparentIndex)
                        cursor += 1
                    }
                }
            }
        } else {
            patch = frameIndices
        }

        let delay = delayCentiseconds(forFrame: framePosition)
        data.append(contentsOf: [0x21, 0xF9, 0x04])
        data.append(UInt8(0x04 | (isPatch ? 0x01 : 0x00)))
        data.append(UInt8(truncatingIfNeeded: delay))
        data.append(UInt8(truncatingIfNeeded: delay >> 8))
        data.append(UInt8(isPatch ? transparentIndex : 0))
        data.append(0x00)

        data.append(0x2C)
        appendWord(left)
        appendWord(top)
        appendWord(right - left)
        appendWord(bottom - top)
        data.append(0x00)

        data.append(UInt8(lzw.minCodeSize))
        patch.withUnsafeBufferPointer { pointer in
            writeSubBlocks(lzw.encode(UnsafeBufferPointer(rebasing: pointer[0..<(right - left) * (bottom - top)])))
        }

        swap(&previousIndices, &frameIndices)
        framePosition += 1
    }

    func finish(to url: URL) -> Bool {
        guard isHeaderWritten, framePosition > 0 else { return false }
        data.append(0x3B)
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    private func appendWord(_ value: Int) {
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    /// 停留时间只能记整厘秒。按「每一帧的结束时刻」取整再相减，
    /// 累计起来不偏——12 帧/秒就是 8、9、8、8、9… 厘秒，而不是每帧都截成 8 厘秒越放越快。
    private func delayCentiseconds(forFrame index: Int) -> Int {
        let scale = 100.0 / Double(frameRate)
        let end = (Double(index + 1) * scale).rounded()
        let start = (Double(index) * scale).rounded()
        return max(2, Int(end) - Int(start))
    }

    private func writeSubBlocks(_ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let count = min(255, bytes.count - offset)
            data.append(UInt8(count))
            data.append(contentsOf: bytes[offset..<offset + count])
            offset += count
        }
        data.append(0x00)
    }
}
