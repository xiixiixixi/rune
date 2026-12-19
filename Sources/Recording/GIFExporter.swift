import AVFoundation
import AppKit
import CoreImage

/// 录屏导出格式。飞书的录屏面板同样提供 MP4 / GIF 两种，GIF 直接进聊天。
enum VideoExportFormat: String, CaseIterable, Identifiable, Sendable {
    case mp4
    case gif

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mp4: "MP4"
        case .gif: "GIF"
        }
    }

    var fileExtension: String { rawValue }
}

/// 视频 → GIF 编码器（不引第三方库，照飞书引擎的做法自己做）。
///
/// 先把整段视频的颜色统计一遍、建一张全片共用的色表，再逐帧量化 + 误差扩散抖动，
/// 最后用自己的 LZW 压缩写成 GIF。对应飞书引擎里 FFmpeg 的
/// palettegen（stats_mode=diff）→ paletteuse（sierra2_4a 抖动）→ GIF 封装 这条流水线。
///
/// 录屏 GIF 要的是"轻"：帧率 12 帧（飞书固定值）、最长边 800px。更高会得到一个
/// 几十兆的文件，发到聊天里基本发不动。
enum GIFExporter {

    /// GIF 编码的默认参数
    enum Defaults {
        /// 最长边像素上限。飞书的 GIF 尺寸上限从程序里读不出来，先沿用原值，等飞书样片核对。
        static let maxDimension: Int = 800
        /// 飞书录 GIF 固定 12 帧/秒
        static let frameRate: Int = 12
    }

    /// 把视频区间编码成 GIF。
    ///
    /// - Parameters:
    ///   - asset: 源视频
    ///   - outputURL: 目标 .gif 路径
    ///   - startTime: 起点（秒）
    ///   - endTime: 终点（秒）；nil = 到片尾
    ///   - maxDimension: 最长边像素上限
    ///   - frameRate: 抽帧帧率
    static func export(
        asset: AVAsset,
        to outputURL: URL,
        startTime: Double = 0,
        endTime: Double? = nil,
        maxDimension: Int = Defaults.maxDimension,
        frameRate: Int = Defaults.frameRate
    ) async -> URL? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        guard duration.isFinite, duration > 0 else { return nil }
        let begin = max(0, min(startTime, duration - 0.05))
        let finish = max(begin + 0.05, min(endTime ?? duration, duration))
        let frameRate = max(1, frameRate)

        let natural = (try? await track.load(.naturalSize)) ?? .zero
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let oriented = natural.applying(transform)
        let sourceWidth = Int(abs(oriented.width).rounded())
        let sourceHeight = Int(abs(oriented.height).rounded())
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }

        // 等比缩到最长边上限
        let longest = max(sourceWidth, sourceHeight)
        let scale = min(1.0, Double(max(maxDimension, 16)) / Double(longest))
        let targetWidth = max(1, Int((Double(sourceWidth) * scale).rounded()))
        let targetHeight = max(1, Int((Double(sourceHeight) * scale).rounded()))

        guard let reader = GIFFrameReader(
            asset: asset,
            track: track,
            duration: duration,
            begin: begin,
            end: finish,
            frameRate: frameRate,
            width: targetWidth,
            height: targetHeight
        ) else { return nil }
        let encoder = GIFEncoder(width: targetWidth, height: targetHeight, frameRate: frameRate)

        // 第一遍：只统计颜色
        guard reader.read({ pixels, bytesPerRow in
            encoder.accumulate(pixels: pixels, bytesPerRow: bytesPerRow)
        }) != nil else { return nil }
        encoder.preparePalette()

        // 第二遍：量化 + 写出
        guard reader.read({ pixels, bytesPerRow in
            encoder.append(pixels: pixels, bytesPerRow: bytesPerRow)
        }) != nil else { return nil }
        return encoder.finish(to: outputURL) ? outputURL : nil
    }
}

/// 按固定帧率从视频里抽帧。每一帧保持到下一帧到来为止（和播放器的显示规则一致）；
/// 需要缩小时用 Lanczos 缩到目标尺寸（飞书引擎的 scale=flags=lanczos）。
/// 不设成 private：编码基准（`EncodingBenchmarkAudit`）拿它当「同款缩图的参照画面」给 GIF 打分。
final class GIFFrameReader {
    private let asset: AVAsset
    private let track: AVAssetTrack
    private let duration: Double
    private let begin: Double
    private let end: Double
    private let frameRate: Int
    private let width: Int
    private let height: Int
    /// 颜色原样进出，不做色彩空间转换
    private let context = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull(),
        .cacheIntermediates: false,
    ])
    private var pool: CVPixelBufferPool?

    init?(
        asset: AVAsset,
        track: AVAssetTrack,
        duration: Double,
        begin: Double,
        end: Double,
        frameRate: Int,
        width: Int,
        height: Int
    ) {
        guard width > 0, height > 0, end > begin else { return nil }
        self.asset = asset
        self.track = track
        self.duration = duration
        self.begin = begin
        self.end = end
        self.frameRate = frameRate
        self.width = width
        self.height = height
    }

    /// 从头到尾抽一遍帧，每帧交给 `body`（像素指针只在这次调用期间有效）。返回抽出的帧数。
    func read(_ body: (UnsafePointer<UInt8>, Int) -> Void) -> Int? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        output.alwaysCopiesSampleData = false
        reader.add(output)
        // 往前多读半秒：起点那一帧要先于起点到来，保持到起点才生效
        let lead = max(0, begin - 0.5)
        let tail = min(duration, end + 1)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: lead, preferredTimescale: 600),
            end: CMTime(seconds: tail, preferredTimescale: 600)
        )
        guard reader.startReading() else { return nil }

        var held: CVPixelBuffer?
        var nextIndex = 0
        var emitted = 0
        let interval = 1.0 / Double(frameRate)

        /// 把「显示时刻早于 limit」的帧都交出去
        func flush(until limit: Double) {
            guard let frame = held else { return }
            while begin + Double(nextIndex) * interval < limit,
                  begin + Double(nextIndex) * interval < end {
                deliver(frame, to: body)
                nextIndex += 1
                emitted += 1
            }
        }

        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            guard seconds.isFinite else { continue }
            flush(until: seconds)
            held = buffer
        }
        flush(until: .infinity)
        return emitted > 0 ? emitted : nil
    }

    private func deliver(_ frame: CVPixelBuffer, to body: (UnsafePointer<UInt8>, Int) -> Void) {
        let ready: CVPixelBuffer
        if CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height {
            ready = frame
        } else {
            guard let scaled = scale(frame) else { return }
            ready = scaled
        }
        CVPixelBufferLockBaseAddress(ready, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(ready, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(ready) else { return }
        body(base.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRow(ready))
    }

    private func scale(_ frame: CVPixelBuffer) -> CVPixelBuffer? {
        if pool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var target: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &target)
        guard let target else { return nil }

        let scaleX = Double(width) / Double(CVPixelBufferGetWidth(frame))
        let scaleY = Double(height) / Double(CVPixelBufferGetHeight(frame))
        let transform = CIFilter(name: "CILanczosScaleTransform")!
        transform.setValue(CIImage(cvPixelBuffer: frame), forKey: kCIInputImageKey)
        transform.setValue(scaleX, forKey: kCIInputScaleKey)
        transform.setValue(scaleY / scaleX, forKey: kCIInputAspectRatioKey)
        guard let image = transform.outputImage else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.render(image.cropped(to: bounds), to: target, bounds: bounds, colorSpace: nil)
        return target
    }
}

/// AVAsset 不是 Sendable，但 GIF 编码过程只读它。包一层明确告知编译器。
final class GIFExportBox: @unchecked Sendable {
    let asset: AVAsset
    init(asset: AVAsset) { self.asset = asset }
}
