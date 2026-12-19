@preconcurrency import AVFoundation
import AppKit
import SwiftUI
@preconcurrency import CoreImage

@MainActor
@Observable
final class VideoEditorModel {
    var player: AVPlayer?
    var duration: Double = 0
    var currentTime: Double = 0
    var trimStart: Double = 0
    var trimEnd: Double = 0
    var isPlaying = false
    var isExporting = false
    var toastMessage: String?
    var thumbnails: [NSImage] = []
    var previewFrame: NSImage?
    var config = BeautifierConfig()

    var videoWidth: Int = 0
    var videoHeight: Int = 0

    var sourceURL: URL?

    var isTrimming = false
    var isCropping = false
    var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)

    var hasTrim: Bool { trimStart > 0.01 || (duration > 0 && trimEnd < duration - 0.01) }
    var hasCrop: Bool { cropRect != CGRect(x: 0, y: 0, width: 1, height: 1) }

    private var timeObserver: Any?

    var trimmedDuration: Double { trimEnd - trimStart }

    var formattedCurrentTime: String { formatTime(currentTime) }
    var formattedDuration: String { formatTime(trimmedDuration) }

    func loadVideo(from url: URL) {
        let resolvedURL: URL
        if let record = HistoryStore.shared.records.first(where: {
            $0.beautifiedPath != nil && URL(fileURLWithPath: $0.beautifiedPath!) == url
        }) {
            resolvedURL = HistoryStore.shared.urlForRecord(record)
        } else {
            resolvedURL = url
        }
        sourceURL = resolvedURL
        config = AppPreferences.defaultBeautifierConfig
        let asset = AVURLAsset(url: resolvedURL)
        let item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item)
        player?.actionAtItemEnd = .pause

        // 首帧单独生成，不等待整条时间轴的 20 张缩略图。
        Task { [weak self] in
            let frame = await Task.detached(priority: .userInitiated) {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 1280, height: 720)
                generator.appliesPreferredTrackTransform = true
                let time = CMTime(seconds: 0.05, preferredTimescale: 600)
                guard let cgImage = try? generator.copyCGImage(at: time, actualTime: nil) else {
                    return VideoThumbnailBatch(images: [])
                }
                return VideoThumbnailBatch(images: [
                    NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    ),
                ])
            }.value
            self?.previewFrame = frame.images.first
        }

        Task {
            if let dur = try? await asset.load(.duration) {
                duration = dur.seconds
                trimEnd = duration
            }
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                let size = try? await track.load(.naturalSize)
                let transform = try? await track.load(.preferredTransform)
                if let size, let transform {
                    let transformed = size.applying(transform)
                    videoWidth = Int(abs(transformed.width))
                    videoHeight = Int(abs(transformed.height))
                }
            }
            // 扬声器与麦克风是两条独立音轨，播放器要把它们混在一起听，
            // 否则只会听到其中一路。
            if let mix = await Self.makeAudioMix(for: asset) {
                item.audioMix = mix
            }
            generateThumbnails()
            setupTimeObserver()
        }
    }

    /// 把一个素材里的所有音轨混成一路。返回 nil 表示只有一条音轨（本来就不需要混）。
    private static func makeAudioMix(for asset: AVAsset) async -> AVMutableAudioMix? {
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard tracks.count > 1 else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map { track in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.setVolume(1.0, at: .zero)
            return parameters
        }
        return mix
    }

    func togglePlayback() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if currentTime >= trimEnd {
                seekTo(trimStart)
            }
            player.play()
            isPlaying = true
        }
    }

    func seekTo(_ time: Double) {
        let cmTime = CMTime(seconds: time, preferredTimescale: 600)
        player?.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = time
    }

    func stepForward() {
        seekTo(min(currentTime + 1.0, trimEnd))
    }

    func stepBackward() {
        seekTo(max(currentTime - 1.0, trimStart))
    }

    func setTrimStart(_ value: Double) {
        trimStart = max(0, min(value, trimEnd - 1.0))
        if currentTime < trimStart { seekTo(trimStart) }
    }

    func resetCrop() { cropRect = CGRect(x: 0, y: 0, width: 1, height: 1) }

    func setTrimEnd(_ value: Double) {
        trimEnd = min(duration, max(value, trimStart + 1.0))
        if currentTime > trimEnd { seekTo(trimEnd) }
    }

    /// 导出录屏。格式可选 MP4 或 GIF（飞书录屏同款）。
    func exportTrimmed(format: VideoExportFormat = .mp4) async -> URL? {
        guard let sourceURL else { return nil }

        let dir = AppPreferences.saveDirectory
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let fileName = "Rune_" + String(stamp) + "." + format.fileExtension
        let outputURL = URL(fileURLWithPath: dir).appendingPathComponent(fileName)

        if format == .gif {
            // 先按视频管线导出一份带特效/裁剪的 MP4，再从它转 GIF——
            // 这样背景、圆角、阴影、裁剪这些效果在 GIF 里同样成立；
            // 直接从原视频抽帧会把效果全丢掉。
            let temporaryURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("Rune_gif_src_" + String(stamp) + ".mp4")
            guard let intermediate = await exportMP4(to: temporaryURL) else { return nil }
            defer { try? FileManager.default.removeItem(at: intermediate) }
            let box = GIFExportBox(asset: AVURLAsset(url: intermediate))
            return await Task.detached(priority: .userInitiated) {
                await GIFExporter.export(asset: box.asset, to: outputURL)
            }.value
        }

        return await exportMP4(to: outputURL)
    }

    /// 走视频管线导出 MP4（带特效与裁剪）。
    private func exportMP4(to outputURL: URL) async -> URL? {
        guard let sourceURL else { return nil }
        let asset = AVURLAsset(url: sourceURL)

        var exportConfig = config
        if exportConfig.style != .none && exportConfig.padding <= 0 {
            exportConfig.padding = 0.06
        }

        let hasEffects = exportConfig.padding > 0 || exportConfig.cornerRadius > 0 || exportConfig.shadowStrength > 0 || exportConfig.style != .none

        if hasEffects || hasCrop {
            return await exportWithEffects(asset: asset, outputURL: outputURL, config: exportConfig)
        }

        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            return nil
        }

        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: trimStart, preferredTimescale: 600),
            end: CMTime(seconds: trimEnd, preferredTimescale: 600)
        )
        // 两路声音（扬声器 + 麦克风）各自独立成轨时，导出要显式混音，
        // 否则只会在成片里保留其中一路。
        if let mix = await Self.makeAudioMix(for: asset) {
            session.audioMix = mix
        }

        await session.export()

        if session.status == .completed {
            return outputURL
        }
        return nil
    }

    private func exportWithEffects(asset: AVURLAsset, outputURL: URL, config: BeautifierConfig) async -> URL? {
        guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else { return nil }

        let naturalSize = (try? await videoTrack.load(.naturalSize)) ?? CGSize(width: 1920, height: 1080)
        let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
        let transformed = naturalSize.applying(transform)
        let fullW = abs(transformed.width)
        let fullH = abs(transformed.height)

        let vidW = fullW * cropRect.width
        let vidH = fullH * cropRect.height

        let shortEdge = min(vidW, vidH)
        let pad = shortEdge * config.padding
        let canvasW = vidW + pad * 2
        let canvasH = vidH + pad * 2
        let cornerRadius = config.cornerRadius * shortEdge

        let composition = AVMutableComposition()

        guard let compVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }

        let timeRange = CMTimeRange(
            start: CMTime(seconds: trimStart, preferredTimescale: 600),
            end: CMTime(seconds: trimEnd, preferredTimescale: 600)
        )

        do {
            try compVideoTrack.insertTimeRange(timeRange, of: videoTrack, at: .zero)
        } catch {
            return nil
        }

        // 所有音轨都进合成（扬声器、麦克风各一条），最后统一混音。
        var compositionAudioTracks: [AVMutableCompositionTrack] = []
        let sourceAudioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        for audioTrack in sourceAudioTracks {
            guard let compAudioTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { continue }
            try? compAudioTrack.insertTimeRange(timeRange, of: audioTrack, at: .zero)
            compositionAudioTracks.append(compAudioTrack)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: canvasW, height: canvasH)
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
        instruction.backgroundColor = CGColor.clear

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideoTrack)

        let cropOffsetX = fullW * cropRect.origin.x
        let cropOffsetY = fullH * cropRect.origin.y
        var finalTransform = transform
        let postCropTranslation: CGAffineTransform
        if transform == .identity {
            postCropTranslation = CGAffineTransform(translationX: -cropOffsetX + pad, y: -cropOffsetY + pad)
        } else {
            let originAfterTransform = CGPoint(x: cropOffsetX, y: cropOffsetY).applying(transform)
            let fullOriginAfterTransform = CGPoint.zero.applying(transform)
            let dx = fullOriginAfterTransform.x - originAfterTransform.x + pad
            let dy = fullOriginAfterTransform.y - originAfterTransform.y + pad
            postCropTranslation = CGAffineTransform(translationX: dx, y: dy)
        }
        finalTransform = finalTransform.concatenating(postCropTranslation)
        layerInstruction.setTransform(finalTransform, at: .zero)

        instruction.layerInstructions = [layerInstruction]
        videoComposition.instructions = [instruction]

        let bgLayer = CALayer()
        bgLayer.frame = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)
        applyBackgroundToLayer(bgLayer, style: config.style, size: CGSize(width: canvasW, height: canvasH))

        if config.shadowStrength > 0 {
            let shadowContainer = CALayer()
            shadowContainer.frame = CGRect(x: pad, y: pad, width: vidW, height: vidH)
            shadowContainer.shadowColor = CGColor(gray: 0, alpha: 1)
            shadowContainer.shadowOpacity = Float(config.shadowStrength * 0.4)
            shadowContainer.shadowRadius = max(4, 20 * config.shadowStrength)
            shadowContainer.shadowOffset = CGSize(width: 0, height: -max(2, 8 * config.shadowStrength))
            shadowContainer.cornerRadius = cornerRadius

            let mask = CALayer()
            mask.frame = shadowContainer.bounds
            mask.cornerRadius = cornerRadius
            mask.backgroundColor = CGColor(gray: 0, alpha: 1)
            shadowContainer.mask = mask

            bgLayer.addSublayer(shadowContainer)
        }

        let videoLayer = CALayer()
        videoLayer.frame = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)

        if cornerRadius > 0 {
            let maskLayer = CAShapeLayer()
            maskLayer.path = CGPath(roundedRect: CGRect(x: pad, y: pad, width: vidW, height: vidH), cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            videoLayer.mask = maskLayer
        }

        let outputLayer = CALayer()
        outputLayer.frame = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)
        outputLayer.addSublayer(bgLayer)
        outputLayer.addSublayer(videoLayer)

        videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer,
            in: outputLayer
        )

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            return nil
        }

        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.videoComposition = videoComposition
        if compositionAudioTracks.count > 1 {
            let mix = AVMutableAudioMix()
            mix.inputParameters = compositionAudioTracks.map { track in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(1.0, at: .zero)
                return parameters
            }
            session.audioMix = mix
        }

        await session.export()

        return session.status == .completed ? outputURL : nil
    }

    private func applyBackgroundToLayer(_ layer: CALayer, style: BackgroundStyle, size: CGSize) {
        switch style {
        case .none:
            layer.backgroundColor = CGColor(gray: 0.1, alpha: 1)
        case .solid(let color):
            layer.backgroundColor = color.cgColor
        case .gradient(let preset):
            let gradientLayer = CAGradientLayer()
            gradientLayer.frame = CGRect(origin: .zero, size: size)
            gradientLayer.colors = preset.stops.map {
                CGColor(red: $0.red, green: $0.green, blue: $0.blue, alpha: 1)
            }
            gradientLayer.startPoint = CGPoint(x: preset.startPoint.x, y: preset.startPoint.y)
            gradientLayer.endPoint = CGPoint(x: preset.endPoint.x, y: preset.endPoint.y)
            layer.addSublayer(gradientLayer)
        case .wallpaper(let source):
            if let image = NSImage(contentsOfFile: source.path),
               let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                layer.contents = cgImage
                layer.contentsGravity = .resizeAspectFill
            }
        case .bundledImage(let assetID):
            if let asset = BundledBackgrounds.asset(byID: assetID),
               let nsImage = asset.image,
               let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                layer.contents = cgImage
                layer.contentsGravity = .resizeAspectFill
            }
        }
    }

    func cleanup() {
        player?.pause()
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
        }
        timeObserver = nil
        player = nil
        previewFrame = nil
    }

    // MARK: - Private

    private func setupTimeObserver() {
        guard let player else { return }
        let interval = CMTime(value: 1, timescale: 30)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = time.seconds
                if self.currentTime >= self.trimEnd && self.isPlaying {
                    self.player?.pause()
                    self.isPlaying = false
                    self.seekTo(self.trimStart)
                }
            }
        }
    }

    private func generateThumbnails() {
        guard let sourceURL, duration > 0 else { return }
        let count = 20
        let step = duration / Double(count)

        Task { [weak self] in
            let batch = await Task.detached(priority: .userInitiated) {
                let asset = AVURLAsset(url: sourceURL)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.maximumSize = CGSize(width: 120, height: 68)
                generator.appliesPreferredTrackTransform = true

                var images: [NSImage] = []
                for index in 0..<count {
                    let time = CMTime(
                        seconds: step * Double(index),
                        preferredTimescale: 600
                    )
                    if let cgImage = try? generator.copyCGImage(at: time, actualTime: nil) {
                        images.append(
                            NSImage(
                                cgImage: cgImage,
                                size: NSSize(width: cgImage.width, height: cgImage.height)
                            )
                        )
                    }
                }
                return VideoThumbnailBatch(images: images)
            }.value
            self?.thumbnails = batch.images
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        return String(format: "%02d:%02d", m, s)
    }
}

/// NSImage 由后台任务完整创建后只读地交回主线程，不会跨线程继续修改。
private struct VideoThumbnailBatch: @unchecked Sendable {
    let images: [NSImage]
}
