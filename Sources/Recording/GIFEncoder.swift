import Foundation

// MARK: - 固定色表

/// 每一帧写进 GIF 的色表：一张写死的 256 色，不随画面变。
/// 2026-12-19 把飞书 5 个 GIF 成片、共 405 帧逐帧拆开核对，每一帧带的都是这同一张表。
/// 它就是 FFmpeg 里「每像素 8 位：红 3 位、绿 3 位、蓝 2 位」（BGR8）那种画面格式自带的标准色表：
/// 红、绿各 8 档（0、36、72 … 252），蓝 4 档（0、85、170、255）；下标 = 蓝<<6 | 绿<<3 | 红。
enum GIFPalette {
    static let entryCount = 256

    static func red(at index: Int) -> Int { (index & 7) * 36 }
    static func green(at index: Int) -> Int { ((index >> 3) & 7) * 36 }
    static func blue(at index: Int) -> Int { (index >> 6) * 85 }

    /// 这个下标显示出来的颜色（0xRRGGBB）
    static func color(at index: Int) -> UInt32 {
        UInt32(red(at: index) << 16 | green(at: index) << 8 | blue(at: index))
    }

    /// 写进文件的 768 个字节：每个下标红、绿、蓝各一字节
    static let bytes: [UInt8] = (0..<entryCount).flatMap { index in
        [UInt8(red(at: index)), UInt8(green(at: index)), UInt8(blue(at: index))]
    }
}

// MARK: - 抖动量化

/// 把一帧画面换成色表下标（对应飞书引擎里 FFmpeg swscale 把画面转成 BGR8 的一步）。
///
/// 三个通道各管各的：通道值先加一个「按位置固定」的小偏移，再四舍五入到最近的档位。
/// 偏移查两张 8×8 的表（红、绿共用一张，蓝另一张），按「行号 & 7、列号 & 7」取；表里的数减 16（蓝减 37）后正负各半。
/// 正好落在两档中间的颜色，偏移小的像素留在下一档、偏移大的进上一档，于是铺成规则的点阵，
/// 而不是误差扩散那种乱麻；点阵按整幅画面的坐标定位，画面动起来时是定住的。
/// 两张表、减的数、取整用的 18 和 43 都照抄 FFmpeg 源码（libswscale），并用飞书的渐变成片核对过：
/// 按这套规则重算，能对上它 95% 的像素（其余是录屏视频自带的压缩噪点）。
final class GIFDither {
    /// 红、绿通道的偏移表（8×8 按行排开；档位间距 36）
    static let fineOffsets: [Int] = [
        17, 9, 23, 15, 16, 8, 22, 14,
        5, 29, 3, 27, 4, 28, 2, 26,
        21, 13, 19, 11, 20, 12, 18, 10,
        0, 24, 6, 30, 1, 25, 7, 31,
        16, 8, 22, 14, 17, 9, 23, 15,
        4, 28, 2, 26, 5, 29, 3, 27,
        20, 12, 18, 10, 21, 13, 19, 11,
        1, 25, 7, 31, 0, 24, 6, 30,
    ]
    /// 蓝通道的偏移表（8×8 按行排开；档位间距 85）
    static let coarseOffsets: [Int] = [
        0, 55, 14, 68, 3, 58, 17, 72,
        37, 18, 50, 32, 40, 22, 54, 35,
        9, 64, 5, 59, 13, 67, 8, 63,
        46, 27, 41, 23, 49, 31, 44, 26,
        2, 57, 16, 71, 1, 56, 15, 70,
        39, 21, 52, 34, 38, 19, 51, 33,
        11, 66, 7, 62, 10, 65, 6, 60,
        48, 30, 43, 25, 47, 29, 42, 24,
    ]

    /// 三张查找表，每张 8 行 × 8 列 × 256 种通道值：行 r 列 c、通道值 v 的结果放在 (r×8 + c)×256 + v。
    /// 红表存红的 3 位下标，绿表存左移 3 位后的绿下标，蓝表存左移 6 位后的蓝下标——
    /// 三张表按位或起来就是色表下标，逐个像素只要查三次表。
    private let red: UnsafeMutablePointer<UInt8>
    private let green: UnsafeMutablePointer<UInt8>
    private let blue: UnsafeMutablePointer<UInt8>

    init() {
        red = UnsafeMutablePointer<UInt8>.allocate(capacity: 8 * 8 * 256)
        green = UnsafeMutablePointer<UInt8>.allocate(capacity: 8 * 8 * 256)
        blue = UnsafeMutablePointer<UInt8>.allocate(capacity: 8 * 8 * 256)
        for row in 0..<8 {
            for column in 0..<8 {
                let cell = (row * 8 + column) * 256
                let fine = Self.fineOffsets[row * 8 + column]
                let coarse = Self.coarseOffsets[row * 8 + column]
                for value in 0..<256 {
                    // 表里的偏移减 16（蓝减 37）后正负各半，加起来平均是 0：正好落在档位上的颜色不会被抖走
                    let soft = min(255, max(0, value + fine - 16))
                    red[cell + value] = UInt8((soft + 18) / 36)
                    green[cell + value] = UInt8(((soft + 18) / 36) << 3)
                    let deep = min(255, max(0, value + coarse - 37))
                    blue[cell + value] = UInt8(((deep + 43) / 85) << 6)
                }
            }
        }
    }

    deinit {
        red.deallocate()
        green.deallocate()
        blue.deallocate()
    }

    /// 整帧量化。`pixels` 是 BGRA，行 0 是画面最上面一行；`output` 至少要有 width × height 字节。
    func quantize(
        pixels: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        width: Int,
        height: Int,
        output: UnsafeMutablePointer<UInt8>
    ) {
        var destination = output
        for y in 0..<height {
            let row = pixels + y * bytesPerRow
            let rowBase = (y & 7) * 8 * 256
            var offset = 0
            for x in 0..<width {
                let cell = rowBase + (x & 7) * 256
                destination.pointee = red[cell + Int(row[offset + 2])]
                    | green[cell + Int(row[offset + 1])]
                    | blue[cell + Int(row[offset])]
                destination += 1
                offset += 4
            }
        }
    }
}

// MARK: - LZW 压缩

/// GIF 的 LZW 压缩：码长从「最小码长 + 1」起，字典满了发清空码重来；比特低位在前。
final class GIFLZWEncoder {
    private var minimumCodeSize = 2
    private var clearCode = 0
    private var endCode = 0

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

    /// 压缩一段像素下标，返回不带子块包装的字节流。
    /// `minCodeSize` 要和这一帧色表的格数对上（格数 ≤ 2^最小码长）。
    func encode(_ pixels: UnsafeBufferPointer<UInt8>, minCodeSize: Int) -> [UInt8] {
        minimumCodeSize = max(2, min(8, minCodeSize))
        clearCode = 1 << minimumCodeSize
        endCode = clearCode + 1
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
        codeSize = minimumCodeSize + 1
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

/// 把一串 BGRA 帧写成 GIF 文件：每帧进来就处理完（`append` 一帧写一帧），最后 `finish`。
///
/// 做法和文件结构照飞书的成片（2026-12-19 逐字节核对，并对照了 FFmpeg 的 GIF 编码器源码）：
/// - 没有全片共用的色表；每一帧带同一张固定的 256 色表（见 `GIFPalette`），像素先量化成它的下标。
/// - 第一帧是整幅画面；之后每帧只存「和上一帧下标不一样的像素」的外接矩形，矩形里没变的像素记成透明。
///   透明格用「这块矩形里没出现过的第一个下标」；256 种颜色全出现了就不带透明，整块重画。
/// - 一个像素都没变的帧，写一个透明的 1×1 小帧放在右下角，只为占住这一帧该停的时间（照样带整张色表）。
/// - 处置方式「不处置」（看的人把新帧叠在上一帧上看）、无限循环、停留时间 8/9 厘秒交替。
final class GIFEncoder {
    let width: Int
    let height: Int
    private let frameRate: Int

    /// 文件头里记的背景色下标（飞书成片里就是这个数；没有全局色表时它不起作用）
    private static let backgroundIndex = 31

    private let dither = GIFDither()
    private let lzw = GIFLZWEncoder()

    /// 这一帧、上一帧每个像素的色表下标
    private var indices: [UInt8]
    private var previousIndices: [UInt8]
    private var patch: [UInt8]
    private var framePosition = 0
    private var data: Data

    init(width: Int, height: Int, frameRate: Int) {
        self.width = width
        self.height = height
        self.frameRate = max(1, frameRate)
        let count = max(1, width * height)
        indices = [UInt8](repeating: 0, count: count)
        previousIndices = [UInt8](repeating: 0, count: count)
        patch = [UInt8](repeating: 0, count: count)
        var data = Data()
        data.reserveCapacity(count)
        self.data = data

        // 文件头：没有全局色表
        data.append(contentsOf: Array("GIF89a".utf8))
        data.append(UInt8(truncatingIfNeeded: width))
        data.append(UInt8(truncatingIfNeeded: width >> 8))
        data.append(UInt8(truncatingIfNeeded: height))
        data.append(UInt8(truncatingIfNeeded: height >> 8))
        data.append(0x70)
        data.append(UInt8(Self.backgroundIndex))
        data.append(0)
        // 循环播放：NETSCAPE 扩展，循环次数 0 = 无限
        data.append(contentsOf: [0x21, 0xFF, 0x0B])
        data.append(contentsOf: Array("NETSCAPE2.0".utf8))
        data.append(contentsOf: [0x03, 0x01, 0x00, 0x00, 0x00])
        self.data = data
    }

    /// 处理并写出一帧。`pixels` 是 BGRA，行 0 是画面最上面一行。
    func append(pixels: UnsafePointer<UInt8>, bytesPerRow: Int) {
        indices.withUnsafeMutableBufferPointer { buffer in
            dither.quantize(
                pixels: pixels,
                bytesPerRow: bytesPerRow,
                width: width,
                height: height,
                output: buffer.baseAddress!
            )
        }

        if framePosition == 0 {
            patch.replaceSubrange(0..<(width * height), with: indices)
            writeFrame(
                patchLength: width * height,
                left: 0,
                top: 0,
                right: width,
                bottom: height,
                transparent: -1
            )
        } else if let changed = changedExtent() {
            // 透明格：这块矩形里没出现过的第一个下标；全出现了就是 -1（不带透明）
            let transparent = unusedIndex(left: changed.left, top: changed.top, right: changed.right, bottom: changed.bottom)
            fillPatch(left: changed.left, top: changed.top, right: changed.right, bottom: changed.bottom, transparent: transparent)
            writeFrame(
                patchLength: (changed.right - changed.left) * (changed.bottom - changed.top),
                left: changed.left,
                top: changed.top,
                right: changed.right,
                bottom: changed.bottom,
                transparent: transparent
            )
        } else {
            writeKeepAliveFrame()
        }
        swap(&indices, &previousIndices)
    }

    func finish(to url: URL) -> Bool {
        guard framePosition > 0 else { return false }
        data.append(0x3B)
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// 和上一帧不一样的像素的范围（右、下不含）；一个都没变返回 nil
    private func changedExtent() -> (left: Int, top: Int, right: Int, bottom: Int)? {
        var minimumX = width
        var minimumY = height
        var maximumX = -1
        var maximumY = -1
        indices.withUnsafeBufferPointer { now in
            previousIndices.withUnsafeBufferPointer { before in
                for y in 0..<height {
                    let current = now.baseAddress! + y * width
                    let earlier = before.baseAddress! + y * width
                    if memcmp(current, earlier, width) == 0 { continue }
                    var rowFirst = width
                    var rowLast = -1
                    for x in 0..<width where current[x] != earlier[x] {
                        rowFirst = min(rowFirst, x)
                        rowLast = x
                    }
                    minimumX = min(minimumX, rowFirst)
                    maximumX = max(maximumX, rowLast)
                    minimumY = min(minimumY, y)
                    maximumY = y
                }
            }
        }
        guard maximumX >= 0 else { return nil }
        return (minimumX, minimumY, maximumX + 1, maximumY + 1)
    }

    /// 这块矩形里没出现过的第一个色表下标；256 种全出现了返回 -1
    private func unusedIndex(left: Int, top: Int, right: Int, bottom: Int) -> Int {
        var seen = [Bool](repeating: false, count: GIFPalette.entryCount)
        indices.withUnsafeBufferPointer { now in
            for y in top..<bottom {
                let row = now.baseAddress! + y * width
                for x in left..<right {
                    seen[Int(row[x])] = true
                }
            }
        }
        return seen.firstIndex(of: false) ?? -1
    }

    /// 把矩形里的像素填进 `patch`：和上一帧下标一样的记成透明格（不带透明时原样写）
    private func fillPatch(left: Int, top: Int, right: Int, bottom: Int, transparent: Int) {
        var cursor = 0
        indices.withUnsafeBufferPointer { now in
            previousIndices.withUnsafeBufferPointer { before in
                for y in top..<bottom {
                    let current = now.baseAddress! + y * width
                    let earlier = before.baseAddress! + y * width
                    for x in left..<right {
                        let index = current[x]
                        if transparent >= 0, index == earlier[x] {
                            patch[cursor] = UInt8(transparent)
                        } else {
                            patch[cursor] = index
                        }
                        cursor += 1
                    }
                }
            }
        }
    }

    /// 画面不用动的一帧：右下角一个透明的 1×1 小帧，只占住这一帧该停的时间。
    /// 透明格取右下角那个像素以外的第一个下标（飞书成片里就是 0）。
    private func writeKeepAliveFrame() {
        let corner = Int(indices[width * height - 1])
        let transparent = corner == 0 ? 1 : 0
        patch[0] = UInt8(transparent)
        writeFrame(
            patchLength: 1,
            left: width - 1,
            top: height - 1,
            right: width,
            bottom: height,
            transparent: transparent
        )
    }

    /// 写出一帧：画面控制扩展 + 图像描述 + 固定的 256 色表 + 压缩过的像素下标。
    /// `transparent` < 0 表示这一帧不带透明格。
    private func writeFrame(
        patchLength: Int,
        left: Int,
        top: Int,
        right: Int,
        bottom: Int,
        transparent: Int
    ) {
        let isPatch = framePosition > 0
        let usesTransparency = isPatch && transparent >= 0
        let delay = delayCentiseconds(forFrame: framePosition)

        // 画面控制扩展：处置方式「不处置」；第一帧之后的帧带透明格
        data.append(contentsOf: [0x21, 0xF9, 0x04])
        data.append(UInt8(usesTransparency ? 0x05 : 0x04))
        data.append(UInt8(truncatingIfNeeded: delay))
        data.append(UInt8(truncatingIfNeeded: delay >> 8))
        data.append(UInt8(usesTransparency ? transparent : Self.backgroundIndex))
        data.append(0x00)

        data.append(0x2C)
        data.append(UInt8(truncatingIfNeeded: left))
        data.append(UInt8(truncatingIfNeeded: left >> 8))
        data.append(UInt8(truncatingIfNeeded: top))
        data.append(UInt8(truncatingIfNeeded: top >> 8))
        data.append(UInt8(truncatingIfNeeded: right - left))
        data.append(UInt8(truncatingIfNeeded: (right - left) >> 8))
        data.append(UInt8(truncatingIfNeeded: bottom - top))
        data.append(UInt8(truncatingIfNeeded: (bottom - top) >> 8))

        // 每一帧带整张 256 色表；压缩的最小码长 8
        data.append(0x87)
        data.append(contentsOf: GIFPalette.bytes)
        data.append(0x08)
        let encoded = patch.withUnsafeBufferPointer { pointer in
            lzw.encode(UnsafeBufferPointer(rebasing: pointer[0..<patchLength]), minCodeSize: 8)
        }
        writeSubBlocks(encoded)
        framePosition += 1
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
