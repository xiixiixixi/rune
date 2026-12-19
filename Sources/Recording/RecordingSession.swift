@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import CoreVideo

/// 录制写入端。
///
/// 音频是**两条独立音轨**：扬声器（系统声音）与麦克风（人声）。
/// 两条轨各自先规范化成同一格式再进写入器——格式不一致的话，
/// 播放器混音和导出都会出问题（飞书的录屏面板也是分开控制的）。
final class RecordingSession: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    /// 系统音频轨（扬声器）
    private let systemAudioInput: AVAssetWriterInput?
    /// 麦克风轨
    private let microphoneInput: AVAssetWriterInput?
    private let systemAudioNormalizer = AudioSampleNormalizer()
    private let microphoneNormalizer = AudioSampleNormalizer()

    /// 画中画合成器（不开摄像头、不开鼠标效果时为 nil）
    private let compositor: RecordingFrameCompositor?
    private let cameraProvider: CameraFrameProvider?
    /// 鼠标点击追踪（开了点击高亮时非 nil）
    private let clickTracker: MouseClickTracker?
    /// 鼠标指针的位置和形状（开了点击高亮时非 nil）
    private let pointerTracker: MousePointerTracker?
    private let clickMapping: CaptureFrameMapping?

    private let lock = NSLock()
    private var _isCapturing = false
    private var _firstTimestamp: CMTime?
    private var _sessionStarted = false

    /// 写入器刚启动时输入还没就绪，那几帧如果直接丢掉，
    /// 成片开头就会缺一小段。这里先攒着，等就绪了按顺序补上。
    private var pendingFrames: [(buffer: CVPixelBuffer, timestamp: CMTime)] = []
    private let maxPendingFrames = 8

    /// 统计：写入器实际拒绝/失败时能看到（验收用）。
    private(set) var droppedAudioSamples: Int = 0
    private(set) var writtenAudioSamples: Int = 0

    /// 统计：鼠标效果画得怎么样（验收用），读写都在 `lock` 里
    private var _frameCount = 0
    private var _pointerFrames = 0
    private var _clickFrames = 0
    private var _overlaySeconds: Double = 0
    private var _slowestOverlay: Double = 0
    private var _firstFrameDelay: Double?
    /// 成片时间轴的起点（第一帧的时刻，和 CACurrentMediaTime 同一时间基准）
    private var _timelineStart: Double?
    /// 统计：点击和成片时间轴对不对得上（验收用）——每次点击落在成片的第几秒、效果从第几秒那一帧开始出现
    private var _clickTimes: [Double] = []
    private var _firstEffectTime: Double?

    var isCapturing: Bool {
        get { lock.withLock { _isCapturing } }
        set { lock.withLock { _isCapturing = newValue } }
    }

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        fps: Int,
        includeSystemAudio: Bool,
        includeMicrophone: Bool,
        cameraProvider: CameraFrameProvider? = nil,
        clickTracker: MouseClickTracker? = nil,
        pointerTracker: MousePointerTracker? = nil,
        clickMapping: CaptureFrameMapping? = nil,
        cameraEffects: RecordingFrameCompositor.CameraEffects = RecordingFrameCompositor.CameraEffects()
    ) throws {
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        // 成片参数照飞书录屏的做法（数字是从飞书程序里读出来的，它写死的就是这些）：
        // H.264（飞书默认不开 HEVC）、平均码率 = 帧率×宽×高÷5、每 3 秒一个关键帧。
        // 飞书还写了「峰值不超过平均的 1.2 倍」，这一条苹果的写入器做不到：
        // 给 H.264 设码率上限，写入器直接报错（2026-12-18 实测），所以只设平均码率，
        // 实际峰值由编码基准（EncodingBenchmarkAudit）量出来，写在报告的「每秒数据量」一行。
        let bitRate = RecordingOutputRules.bitRate(width: width, height: height, fps: fps)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: RecordingOutputRules.keyFrameInterval(fps: fps),
            ] as [String: Any],
        ]

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true

        adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        writer.add(videoInput)

        // 音轨参数与 AudioSampleConverter.canonicalFormat 一致：
        // 48kHz / 双声道。
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]

        if includeSystemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            systemAudioInput = input
        } else {
            systemAudioInput = nil
        }

        if includeMicrophone {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            microphoneInput = input
        } else {
            microphoneInput = nil
        }

        if cameraProvider != nil || clickTracker != nil || pointerTracker != nil {
            let compositor = RecordingFrameCompositor(cameraEffects: cameraEffects)
            compositor.prepare(width: width, height: height)
            self.compositor = compositor
        } else {
            compositor = nil
        }
        self.cameraProvider = cameraProvider
        self.clickTracker = clickTracker
        self.pointerTracker = pointerTracker
        self.clickMapping = clickMapping
    }

    /// 启动写入器，并且**等到视频输入就绪**再返回。
    ///
    /// 不等的话，写入器刚起来的那几十毫秒里输入还没就绪，
    /// 头几帧会被直接丢掉——成片开头缺一小段，而且这种缺失很难被察觉。
    func startWriting() async -> Bool {
        writer.startWriting()
        guard writer.status == .writing else { return false }
        for _ in 0..<100 {
            if videoInput.isReadyForMoreMediaData { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return writer.status == .writing
    }

    func appendVideoSample(_ sampleBuffer: CMSampleBuffer) {
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let shouldStartSession: Bool

        lock.lock()
        guard _isCapturing else { lock.unlock(); return }
        if !_sessionStarted {
            _firstTimestamp = timestamp
            _sessionStarted = true
            shouldStartSession = true
            // 首帧的时间戳和「现在」差多少：差几毫秒说明两边是同一个时钟，鼠标效果才能按帧的时刻算
            _firstFrameDelay = CACurrentMediaTime() - CMTimeGetSeconds(timestamp)
            _timelineStart = CMTimeGetSeconds(timestamp)
        } else {
            shouldStartSession = false
        }
        _frameCount += 1
        let timelineStart = _timelineStart
        lock.unlock()

        if shouldStartSession {
            writer.startSession(atSourceTime: timestamp)
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // 鼠标效果按「这一帧显示的时刻」算，而不是按「现在」：
        // 帧从出现到处理完有小半拍延迟，点击效果只活半秒，差这一点看得出点击和圆不同步。
        let frameTime = Self.displayTime(of: timestamp, fallback: CACurrentMediaTime())

        // 当前还在显示的点击效果（没有点击时这里是空数组）
        var clicks: [RecordingFrameCompositor.ClickMark] = []
        var clickTimes: [Double] = []
        var firstEffectTime: Double?
        if let clickTracker, let clickMapping {
            // 多留 0.25 秒：哪些点击该出现在这一帧，交给下面按「这一帧的时刻」来判断
            for mark in clickTracker.recentMarks(within: MouseClickTracker.highlightDuration + 0.25) {
                let age = frameTime - mark.timestamp
                // 这一帧显示时点击还没发生、或者效果已经放完：不画也不计数。
                // 2026-12-19 真录实测：不加这一句，0.5 秒的效果被数成 22 帧（多算了淡出完之后的空白帧）。
                guard age >= 0, age < MouseClickTracker.highlightDuration else { continue }
                guard let pixel = clickMapping.pixel(for: mark.point) else { continue }
                clicks.append(RecordingFrameCompositor.ClickMark(point: pixel, age: age))
                if let timelineStart {
                    clickTimes.append(mark.timestamp - timelineStart)
                    if firstEffectTime == nil { firstEffectTime = frameTime - timelineStart }
                }
            }
        }

        // 这一帧的指针：位置按这一帧显示的时刻回查，形状觉得可能变了才去重新取
        var cursor: RecordingFrameCompositor.CursorMark?
        if let pointerTracker, let clickMapping {
            pointerTracker.requestShape()
            let perPoint = clickMapping.pixelsPerPoint
            if let sample = pointerTracker.sample(at: frameTime, pixelsPerPoint: perPoint),
               let pixel = clickMapping.pixel(for: sample.location) {
                cursor = RecordingFrameCompositor.CursorMark(
                    point: pixel,
                    hotSpot: CGPoint(x: sample.hotSpot.x * perPoint, y: sample.hotSpot.y * perPoint),
                    size: CGSize(width: sample.imagePoints.width * perPoint, height: sample.imagePoints.height * perPoint),
                    image: sample.image
                )
            }
        }

        var output = pixelBuffer
        let cameraFrame = cameraProvider?.latestFrame
        if let compositor, cameraFrame != nil || !clicks.isEmpty || cursor != nil {
            let started = CACurrentMediaTime()
            output = compositor.render(
                screen: pixelBuffer,
                camera: cameraFrame,
                clicks: clicks,
                cursor: cursor,
                cameraRotation: cameraProvider?.rotationAngle ?? 0,
                pixelsPerPoint: clickMapping?.pixelsPerPoint ?? 1
            )
            let spent = CACurrentMediaTime() - started
            lock.lock()
            _overlaySeconds += spent
            _slowestOverlay = max(_slowestOverlay, spent)
            if cursor != nil { _pointerFrames += 1 }
            if !clicks.isEmpty { _clickFrames += 1 }
            _clickTimes.append(contentsOf: clickTimes)
            if _firstEffectTime == nil { _firstEffectTime = firstEffectTime }
            lock.unlock()
        }

        guard videoInput.isReadyForMoreMediaData else {
            // 输入还没就绪：先攒着，别把开头的帧丢了。
            lock.lock()
            pendingFrames.append((output, timestamp))
            if pendingFrames.count > maxPendingFrames {
                pendingFrames.removeFirst()
            }
            lock.unlock()
            return
        }

        // 先把之前攒下的帧按顺序补上，再写当前帧。
        lock.lock()
        let backlog = pendingFrames
        pendingFrames.removeAll()
        lock.unlock()
        for item in backlog {
            adaptor.append(item.buffer, withPresentationTime: item.timestamp)
        }
        adaptor.append(output, withPresentationTime: timestamp)
    }

    /// 这一帧显示的时刻，和 CACurrentMediaTime 用同一个时间基准（鼠标事件、点击记的时刻也是它）。
    /// 采集给的时间戳正常就是这个基准；万一不是（和「现在」差出一秒以上），退回用「现在」。
    private static func displayTime(of timestamp: CMTime, fallback now: CFTimeInterval) -> CFTimeInterval {
        let seconds = CMTimeGetSeconds(timestamp)
        return seconds.isFinite && abs(seconds - now) < 1 ? seconds : now
    }

    /// 扬声器（系统声音）
    func appendSystemAudioSample(_ sampleBuffer: CMSampleBuffer) {
        appendAudioSample(sampleBuffer, to: systemAudioInput, normalizer: systemAudioNormalizer)
    }

    /// 麦克风（人声）
    func appendMicrophoneSample(_ sampleBuffer: CMSampleBuffer) {
        appendAudioSample(sampleBuffer, to: microphoneInput, normalizer: microphoneNormalizer)
    }

    private func appendAudioSample(
        _ sampleBuffer: CMSampleBuffer,
        to input: AVAssetWriterInput?,
        normalizer: AudioSampleNormalizer
    ) {
        lock.lock()
        guard _isCapturing, _sessionStarted else { lock.unlock(); return }

        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let first = _firstTimestamp, timestamp >= first else { lock.unlock(); return }

        lock.unlock()

        guard let input else { return }
        guard input.isReadyForMoreMediaData else {
            lock.lock(); droppedAudioSamples += 1; lock.unlock()
            return
        }
        guard let normalized = normalizer.canonicalize(sampleBuffer) else {
            lock.lock(); droppedAudioSamples += 1; lock.unlock()
            return
        }
        input.append(normalized)
        lock.lock(); writtenAudioSamples += 1; lock.unlock()
    }

    func finishInputs() {
        // 收尾前把还攒着的帧补上（就绪的话），别让结尾也缺一截。
        if videoInput.isReadyForMoreMediaData {
            lock.lock()
            let backlog = pendingFrames
            pendingFrames.removeAll()
            lock.unlock()
            for item in backlog {
                adaptor.append(item.buffer, withPresentationTime: item.timestamp)
            }
        }
        videoInput.markAsFinished()
        systemAudioInput?.markAsFinished()
        microphoneInput?.markAsFinished()
    }

    func finishWriting() async {
        await writer.finishWriting()
    }

    func cancelWriting() {
        writer.cancelWriting()
    }

    /// 写入器最终的错误（验收用：失败时要能说出原因，而不是"文件没出来"）。
    var writerError: String? {
        guard writer.status == .failed, let error = writer.error else { return nil }
        return error.localizedDescription
    }

    var writerStatus: String { String(describing: writer.status) }

    /// 写入器是否正常收尾
    var didFinishSuccessfully: Bool { writer.status == .completed }

    /// 录制期间的统计（验收报告用）
    var diagnostics: [String] {
        lock.withLock {
            func milliseconds(_ seconds: Double) -> String {
                String(format: "%.1f", seconds * 1000)
            }
            var lines: [String] = []
            if let delay = _firstFrameDelay {
                lines.append("首帧延迟: \(milliseconds(delay)) 毫秒（这一帧的时刻到处理它的时刻；是个小数说明帧的时间戳和鼠标事件用同一个时钟）")
            }
            lines.append(
                "鼠标效果: 共 \(_frameCount) 帧，其中画了指针 \(_pointerFrames) 帧、点击效果 \(_clickFrames) 帧；"
                + "合成每帧平均 \(milliseconds(_frameCount > 0 ? _overlaySeconds / Double(_frameCount) : 0)) 毫秒，最慢 \(milliseconds(_slowestOverlay)) 毫秒"
            )
            if let firstClick = _clickTimes.min(), let firstEffect = _firstEffectTime {
                lines.append(
                    "点击同步: 第一次点击落在成片第 \(String(format: "%.3f", firstClick)) 秒，"
                    + "点击效果从第 \(String(format: "%.3f", firstEffect)) 秒那一帧开始出现"
                    + "（相差 \(milliseconds(firstEffect - firstClick)) 毫秒，正常是 0 到一帧之间）"
                )
            }
            return lines
        }
    }
}

/// 录屏成片的尺寸和码率规则，照飞书录屏的做法。
enum RecordingOutputRules {
    /// 选区最大 1920×1080 **点**，超了等比缩小。上限是拿「点」去比的，不是像素：
    /// 飞书 2026-12-19 实测，2 倍屏上选满屏（1916×1076 点），成片是 3832×2152 像素，一点没缩——
    /// 像素数 = 点数 × 屏幕倍率。如果按像素封顶，这一段会被压到 1920×1080，清晰度只剩一半。
    static let maxWidth = 1920
    static let maxHeight = 1080

    /// 平均码率（比特/秒）= 帧率 × 宽 × 高 ÷ 5，宽高是成片的像素数。
    /// 飞书实测：2272×1192、30 帧的成片稳定在 16.0–16.5 兆比特/秒，3832×2152 是 48.6–50.5。
    static func bitRate(width: Int, height: Int, fps: Int) -> Int {
        max(1, fps) * width * height / 5
    }

    /// 关键帧间隔（帧数）：每 3 秒一个。
    static func keyFrameInterval(fps: Int) -> Int {
        max(1, fps) * 3
    }

    /// 选区（点）和它所在屏幕的倍率 → 成片的像素尺寸。
    ///
    /// 第一步看选区有没有超过 1920×1080 点，超了等比缩到上限以内；
    /// 第二步乘上屏幕倍率得到像素（2 倍屏就是乘 2）；
    /// 最后宽高都取偶数（H.264 编码器的要求）。
    static func outputSize(widthPoints: Double, heightPoints: Double, scale: Double) -> (width: Int, height: Int) {
        var width = max(1, widthPoints)
        var height = max(1, heightPoints)
        if width > Double(maxWidth) || height > Double(maxHeight) {
            let ratio = min(Double(maxWidth) / width, Double(maxHeight) / height)
            width *= ratio
            height *= ratio
        }
        let factor = max(1, scale)
        return (evenPixels(width * factor), evenPixels(height * factor))
    }

    /// 像素数向下取到偶数。
    /// 加一个极小的量再取整：防止 1728 被小数运算算成 1727.999… 而少两格。
    private static func evenPixels(_ value: Double) -> Int {
        max(2, Int((value / 2 + 0.000_001).rounded(.down)) * 2)
    }
}
