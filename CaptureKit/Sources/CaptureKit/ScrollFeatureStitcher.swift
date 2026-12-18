// ScrollFeatureStitcher.swift — 飞书同款长截图拼接内核的 Swift 外壳。
//
// 内核在 CaptureKitCV（OpenCV ORB 特征点配对），这里只做三件事：
// 1. 把一帧截图变成内核要的两种灰度图：
//    - work：等比缩到约 720 宽，用来找特征点（飞书也是先缩小再找）；
//    - exact：行数不变、每隔几列取一列，用来把位移精确到原始分辨率的一行。
// 2. 每帧的特征点只算一次：先当「当前帧」参与比对，被接受后直接当「参考帧」。
// 3. 把 C 的状态码翻译成调用方好判断的枚举。
//
// 和飞书不同的两处（都是飞书实测会拼错的地方，见 CKFeatureStitch.mm 文件头）：
// 候选位移要逐像素复核，打平时按 `expectedRows`（自动滚动知道的步长）选。

import CaptureKitCV
import CoreGraphics
import Foundation

public final class ScrollFeatureStitcher: @unchecked Sendable {

    public struct Options: Sendable, Equatable {
        /// ORB 特征点数量上限（飞书日志里每帧约 930–1070 个）。
        public var features: Int32 = 1000
        /// 重叠区截尾均分的上限（0–255 灰度差），超过视为对不上。
        public var maximumResidual: Double = 18
        /// 最大位移组至少要有的配对数。
        public var minimumSupport: Int32 = 16
        /// 最大位移组至少占「这个位移下可能配得上的特征点」的比例（飞书实测阈值在 8%–15% 之间；
        /// 飞书按整帧特征点总数算，大步滚动会被它自己的闸门卡死，这里只算重叠区里的）。
        public var minimumSupportRatio: Double = 0.10
        /// 配对距离比上限（Lowe ratio）。
        public var ratioThreshold: Double = 0.8
        /// 工作尺度（找特征点用）的宽度上限。
        public var workWidth: Int = 720
        /// exact 尺度每几列取一列。
        public var columnStride: Int = 4

        public init() {}
    }

    public enum Outcome: Sendable, Equatable {
        /// 内容在画面里移动了 `rows` 行：> 0 向上（页面向下滚），< 0 向下。
        case moved(rows: Int)
        /// 两帧内容相同。
        case unchanged
        /// 证据不足（特征点 / 配对太少，或重叠区对不上）。
        case insufficient
        /// 画面在缩放而不是平移。
        case scaleChanged
        case failed
    }

    public struct Candidate: Sendable, Equatable {
        /// 候选位移（工作尺度的整行）。
        public let rows: Int
        public let matches: Int
        /// 按这个位移对齐后重叠区的截尾均分；-1 = 没有参与复核。
        public let residual: Double
        /// 这个位移下参与打分的有内容小块数；-1 = 没有参与复核。
        public let informativeTiles: Int
    }

    public struct Report: Sendable, Equatable {
        public let outcome: Outcome
        public let matches: Int
        public let keypoints: Int
        public let currentKeypoints: Int
        public let residual: Double
        /// 参与打分的有内容小块数（纯色块不算）。
        public let informativeTiles: Int
        /// 配对 + 复核 + 精修的耗时（毫秒），不含两帧各自找特征点的时间。
        public let costMilliseconds: Double
        public let candidates: [Candidate]

        /// 可信位移（只在 `outcome == .moved` 时非 nil）。
        public var rows: Int? {
            if case .moved(let rows) = outcome { return rows }
            return nil
        }
    }

    /// 一帧画面：两种尺度的灰度图 + 算好的特征点。释放时顺带释放内核里的内存。
    public final class Frame: @unchecked Sendable {
        /// 全分辨率的行数与列数。
        public let width: Int
        public let height: Int
        let handle: OpaquePointer

        fileprivate init(handle: OpaquePointer, width: Int, height: Int) {
            self.handle = handle
            self.width = width
            self.height = height
        }

        deinit {
            CKFeatureFrameRelease(handle)
        }

        public var keypointCount: Int {
            Int(CKFeatureFrameKeypointCount(handle))
        }
    }

    public static var openCVVersion: String {
        String(cString: CKFeatureOpenCVVersion())
    }

    private let options: Options
    private var matchOptions: CKFeatureMatchOptions {
        var value = CKFeatureMatchOptions()
        CKFeatureMatchOptionsSetDefaults(&value)
        value.features = options.features
        value.ratioThreshold = options.ratioThreshold
        value.minimumSupport = options.minimumSupport
        value.minimumSupportRatio = options.minimumSupportRatio
        value.maximumResidual = options.maximumResidual
        return value
    }

    public init(options: Options = Options()) {
        self.options = options
    }

    // MARK: - 建帧

    /// 把一张截图变成内核可用的一帧。
    public func makeFrame(from image: CGImage) -> Frame? {
        let workSize = workSize(for: image)
        guard image.width >= 32, image.height >= 32,
              let workPixels = Self.gray(image, width: workSize.width, height: workSize.height),
              let exact = exactGray(image) else { return nil }
        return makeFrame(
            work: ScrollGrayFrame(pixels: workPixels, width: workSize.width, height: workSize.height),
            exact: exact
        )
    }

    /// 由现成的两种灰度图建帧（测试或离线比对用）。
    public func makeFrame(work: ScrollGrayFrame, exact: ScrollGrayFrame) -> Frame? {
        guard work.pixels.count == work.width * work.height,
              exact.pixels.count == exact.width * exact.height else { return nil }
        var settings = matchOptions
        let handle = work.pixels.withUnsafeBufferPointer { workPixels -> OpaquePointer? in
            exact.pixels.withUnsafeBufferPointer { exactPixels -> OpaquePointer? in
                var workView = CKGrayView(
                    pixels: workPixels.baseAddress, width: Int32(work.width),
                    height: Int32(work.height), bytesPerRow: Int32(work.width))
                var exactView = CKGrayView(
                    pixels: exactPixels.baseAddress, width: Int32(exact.width),
                    height: Int32(exact.height), bytesPerRow: Int32(exact.width))
                return CKFeatureFrameCreate(&workView, &exactView, &settings)
            }
        }
        guard let handle else { return nil }
        return Frame(handle: handle, width: exact.width, height: exact.height)
    }

    /// 截图对应的工作尺度尺寸（等比缩小，不超过 `workWidth`）。
    public func workSize(for image: CGImage) -> (width: Int, height: Int) {
        let width = min(options.workWidth, image.width)
        let height = max(8, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        return (width, height)
    }

    /// 当前帧只转成 exact 灰度图（不算特征点），配合 `looksUnchanged` 先便宜地筛掉没动的帧。
    public func exactGray(_ image: CGImage) -> ScrollGrayFrame? {
        let width = max(8, (image.width + options.columnStride - 1) / options.columnStride)
        guard let pixels = Self.gray(image, width: width, height: image.height) else { return nil }
        return ScrollGrayFrame(pixels: pixels, width: width, height: image.height)
    }

    /// 当前帧只转成工作尺度灰度图（不算特征点）。
    public func workGray(_ image: CGImage) -> ScrollGrayFrame? {
        let size = workSize(for: image)
        guard let pixels = Self.gray(image, width: size.width, height: size.height) else { return nil }
        return ScrollGrayFrame(pixels: pixels, width: size.width, height: size.height)
    }

    // MARK: - 比对

    /// 快速判断当前帧和参考帧是否「没有变化」：只比像素，不算特征点。
    /// 页面还没响应滚轮、或只有动图 / 光标在变时为 true，这一帧直接丢掉。
    public func looksUnchanged(reference: Frame, currentExact: ScrollGrayFrame) -> Bool {
        guard currentExact.pixels.count == currentExact.width * currentExact.height,
              currentExact.width == reference.width, currentExact.height == reference.height else {
            return false
        }
        return currentExact.pixels.withUnsafeBufferPointer { buffer -> Bool in
            var view = CKGrayView(
                pixels: buffer.baseAddress, width: Int32(currentExact.width),
                height: Int32(currentExact.height), bytesPerRow: Int32(currentExact.width))
            return CKFeatureReferenceMatchesExactly(reference.handle, &view)
        }
    }

    /// 当前帧与参考帧比对。
    ///
    /// - Parameter expectedRows: 期望位移（全分辨率行；自动滚动知道步长时传入，0 = 没有先验）。
    ///   只在几个候选同样可信时用来打破平局（周期版式的页面）。
    public func match(reference: Frame, current: Frame, expectedRows: Int = 0) -> Report {
        guard reference.width == current.width, reference.height == current.height else {
            return Report(
                outcome: .failed, matches: 0, keypoints: reference.keypointCount,
                currentKeypoints: current.keypointCount, residual: -1, informativeTiles: 0,
                costMilliseconds: 0, candidates: [])
        }
        var settings = matchOptions
        settings.expectedRows = Int32(clamping: expectedRows)
        var result = CKFeatureMatchResult()
        CKFeatureMatch(reference.handle, current.handle, &settings, &result)
        let candidateLimit = Int(CKFeatureCandidateLimit)
        let candidateCount = min(Int(result.candidateCount), candidateLimit)
        var candidates: [Candidate] = []
        candidates.reserveCapacity(candidateCount)
        // C 的定长数组在 Swift 里是元组，要先转成指针才能按下标读。
        withUnsafePointer(to: &result.candidates) { pointer in
            pointer.withMemoryRebound(to: CKDisplacementCandidate.self, capacity: candidateLimit) { buffer in
                for index in 0..<candidateCount {
                    candidates.append(Candidate(
                        rows: Int(buffer[index].rows),
                        matches: Int(buffer[index].matches),
                        residual: buffer[index].residual,
                        informativeTiles: Int(buffer[index].informativeTiles)
                    ))
                }
            }
        }
        let outcome: Outcome
        switch Int(result.status) {
        case Int(CKFeatureStatusMoved):
            outcome = .moved(rows: Int(result.scrollDownRows))
        case Int(CKFeatureStatusUnchanged):
            outcome = .unchanged
        case Int(CKFeatureStatusScaleChanged):
            outcome = .scaleChanged
        case Int(CKFeatureStatusFailed):
            outcome = .failed
        default:
            outcome = .insufficient
        }
        return Report(
            outcome: outcome,
            matches: Int(result.matches),
            keypoints: Int(result.keypoints),
            currentKeypoints: Int(result.currentKeypoints),
            residual: result.residual,
            informativeTiles: Int(result.informativeTiles),
            costMilliseconds: result.costMs,
            candidates: candidates
        )
    }

    // MARK: - 灰度转换

    /// 画进 8 位灰度上下文，行主序返回。
    static func gray(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let created = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let base = bytes.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return created ? pixels : nil
    }
}
