@preconcurrency import CoreImage
import CoreMedia
import Foundation

/// 把叠加层画到屏幕帧上（画中画 + 鼠标高亮/点击效果 + 指针）。
///
/// 用 Core Image 一次完成「拷贝 + 叠加」：既不用手写逐行 memcpy，
/// 也不用在位图上下文里纠结坐标系上下翻转（位图上下文和 Core Image 的原点方向
/// 相反，是这类合成最容易出错的地方）。
/// CIImage 从像素缓冲读进来时方向已经是对的，直接 `composited(over:)` 即可。
///
/// **没有任何叠加内容时原样返回屏幕帧**：不开摄像头、不开鼠标效果的录制完全不产生额外开销。
final class RecordingFrameCompositor: @unchecked Sendable {

    /// 画中画小窗在画面里的位置与大小。
    struct Layout {
        /// 距离边缘的内缩（像素）
        var inset: CGFloat = 56
        /// 小窗宽度占画面宽度的比例
        var widthRatio: CGFloat = 0.22
        /// 小窗高度占画面宽度的比例（按宽度算，保证 4:3 左右的比例）
        var heightRatio: CGFloat = 0.165
        /// 圆角
        var cornerRadius: CGFloat = 18
    }

    /// 一个点击效果。
    struct ClickMark {
        /// 点击处在画面里的位置（像素，左上原点）
        let point: CGPoint
        /// 点击后已经过去多久（秒）
        let age: TimeInterval
    }

    /// 这一帧的鼠标指针。飞书的鼠标高亮和点击效果都画在指针**下面**，
    /// 所以指针不能交给系统画，要等效果画完自己补上去（见 `MousePointerTracker`）。
    struct CursorMark {
        /// 热点（箭头尖端）在画面里的位置（像素，左上原点）
        let point: CGPoint
        /// 热点在指针图像里的位置（像素）
        let hotSpot: CGPoint
        /// 指针图像要画成多大（像素）
        let size: CGSize
        /// 指针图像
        let image: CGImage
    }

    /// 鼠标效果的外观，照飞书录屏的成片量的（2026-12-19）。
    /// 单位是「点」，画的时候乘上画面每个点有几个像素。
    enum PointerStyle {
        /// 鼠标高亮：指针下面一个黑色的圆。半径（点）、不透明度
        static let highlightRadius: CGFloat = 18.5
        static let highlightAlpha: CGFloat = 0.09
        /// 点击效果：浅灰的圆（187,190,196），不透明度 0.8，
        /// 半径 7 点长到 12 点（长到头占总时长的七成），然后淡出。总时长见 `MouseClickTracker.highlightDuration`。
        static let clickRed: CGFloat = 187.0 / 255
        static let clickGreen: CGFloat = 190.0 / 255
        static let clickBlue: CGFloat = 196.0 / 255
        static let clickAlpha: CGFloat = 0.8
        static let clickRadiusFrom: CGFloat = 7
        static let clickRadiusTo: CGFloat = 12
        static let clickGrowthShare: CGFloat = 0.7
    }

    /// 摄像头画面的三个效果（飞书录屏同款）。全关时合成链路和原来一字不差。
    struct CameraEffects: Equatable, Sendable {
        /// 美颜：磨皮。
        var beautify = false
        /// 镜像：左右翻转。
        var mirror = false
        /// 背景虚化：人物分割后只把背景糊掉。
        var blurBackground = false

        init(beautify: Bool = false, mirror: Bool = false, blurBackground: Bool = false) {
            self.beautify = beautify
            self.mirror = mirror
            self.blurBackground = blurBackground
        }

        init(options: RecordingOptions) {
            self.init(
                beautify: options.beautifyCamera,
                mirror: options.mirrorCamera,
                blurBackground: options.blurCameraBackground
            )
        }

        var isEnabled: Bool { beautify || mirror || blurBackground }
    }

    private let layout: Layout
    private let cameraEffects: CameraEffects
    private let ciContext: CIContext
    private var pool: CVPixelBufferPool?
    private let lock = NSLock()

    init(layout: Layout = Layout(), cameraEffects: CameraEffects = CameraEffects()) {
        self.layout = layout
        self.cameraEffects = cameraEffects
        // workingColorSpace / outputColorSpace 传 NSNull = 不做色彩空间转换，
        // 屏幕原本是什么颜色就录成什么颜色。
        self.ciContext = CIContext(options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull()
        ])
    }

    /// 准备一块与画面同尺寸的像素缓冲池（开机时调用一次）。
    func prepare(width: Int, height: Int) {
        lock.lock()
        defer { lock.unlock() }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var newPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(
            nil,
            nil,
            attributes as CFDictionary,
            &newPool
        )
        pool = newPool
    }

    /// 合成一帧。
    /// - Parameters:
    ///   - screen: 屏幕帧
    ///   - camera: 摄像头帧；nil 表示这一帧没有摄像头画面
    ///   - clicks: 还在显示的点击效果；空数组表示没有
    ///   - cursor: 这一帧的鼠标指针；nil 表示不自己画指针
    ///   - cameraRotation: 摄像头画面需要旋转的角度（度）
    ///   - pixelsPerPoint: 画面里一个点有几个像素（鼠标效果按点定大小，要靠它换算）
    /// - Returns: 合成后的帧；失败时退回原屏幕帧，绝不因为叠加层把录屏搞挂。
    func render(
        screen: CVPixelBuffer,
        camera: CVPixelBuffer?,
        clicks: [ClickMark] = [],
        cursor: CursorMark? = nil,
        cameraRotation: CGFloat = 0,
        pixelsPerPoint: CGFloat = 1
    ) -> CVPixelBuffer {
        guard camera != nil || !clicks.isEmpty || cursor != nil else { return screen }

        lock.lock()
        let currentPool = pool
        lock.unlock()
        guard let currentPool else { return screen }

        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, currentPool, &output) == kCVReturnSuccess,
              let output else { return screen }

        let screenImage = CIImage(cvPixelBuffer: screen)
        let bounds = screenImage.extent
        guard bounds.width > 1, bounds.height > 1 else { return screen }

        var composite = screenImage
        if let camera {
            var cameraImage = CIImage(cvPixelBuffer: camera)

            // 旋转（绕中心）。摄像头传感器多半竖着装，不转会躺倒。
            if abs(cameraRotation) > 0.01 {
                let center = CGPoint(x: cameraImage.extent.midX, y: cameraImage.extent.midY)
                let toOrigin = CGAffineTransform(translationX: -center.x, y: -center.y)
                let back = CGAffineTransform(translationX: center.x, y: center.y)
                cameraImage = cameraImage
                    .transformed(by: toOrigin)
                    .transformed(by: CGAffineTransform(rotationAngle: cameraRotation))
                    .transformed(by: back)
            }

            let target = targetRect(in: bounds.size)
            let fitted = aspectFit(cameraImage, into: target)
            // 效果放在缩放**之后**：分割、模糊只处理小窗那么大的图，开销与
            // 摄像头原始分辨率无关。
            let bubble = cameraEffects.isEnabled
                ? Self.applyCameraEffects(fitted, effects: cameraEffects)
                : fitted
            composite = bubble.composited(over: composite)
        }

        ciContext.render(
            composite,
            to: output,
            bounds: CGRect(origin: .zero, size: bounds.size),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        if !clicks.isEmpty || cursor != nil {
            drawPointerEffects(
                clicks: clicks,
                cursor: cursor,
                in: output,
                width: Int(bounds.width),
                height: Int(bounds.height),
                pixelsPerPoint: pixelsPerPoint
            )
        }
        return output
    }

    /// 画中画小窗的矩形（Core Image 坐标系：原点在左下）。
    private func targetRect(in size: CGSize) -> CGRect {
        let width = size.width * layout.widthRatio
        let height = size.width * layout.heightRatio
        let inset = min(layout.inset, size.width * 0.06)
        return CGRect(
            x: size.width - width - inset,
            y: inset,
            width: width,
            height: height
        )
    }

    /// 等比缩放并居中到目标矩形。
    private func aspectFit(_ image: CIImage, into rect: CGRect) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let scale = min(rect.width / extent.width, rect.height / extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let scaledExtent = scaled.extent
        let dx = rect.minX - scaledExtent.minX + (rect.width - scaledExtent.width) / 2
        let dy = rect.minY - scaledExtent.minY + (rect.height - scaledExtent.height) / 2
        return scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
    }

    /// 摄像头画面效果，全是系统自带的 Core Image 滤镜，整条链在 GPU 上跑。
    ///
    /// 顺序：镜像（纯翻转）→ 背景虚化 → 美颜。虚化要靠人物分割，必须在磨皮之前
    /// 看到原始画面；翻转放最前面，后两步在翻转后的坐标里做，位置才对得上。
    static func applyCameraEffects(_ image: CIImage, effects: CameraEffects) -> CIImage {
        var result = image
        let extent = result.extent
        guard extent.width > 1, extent.height > 1 else { return result }

        if effects.mirror {
            result = result
                .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                .transformed(by: CGAffineTransform(translationX: extent.maxX + extent.minX, y: 0))
        }

        if effects.blurBackground {
            // 系统的人物分割滤镜：输出一张蒙版，分辨率低于原图（快速档约 192×256）。
            let mask = result.applyingFilter(
                "CIPersonSegmentation",
                parameters: ["inputQualityLevel": 2]
            )
            let maskExtent = mask.extent
            let scaleX = extent.width / max(1, maskExtent.width)
            let scaleY = extent.height / max(1, maskExtent.height)
            let fullMask = mask
                .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
                // 这张蒙版是“纯红”的：人物 = 红 255、绿蓝 0，背景全 0。混合滤镜
                // 不看红色通道，直接拿去用会把整张图都当成背景糊掉（实测）。
                // 先把红通道复制到三个通道，变成真正的灰度蒙版。
                .applyingFilter(
                    "CIColorMatrix",
                    parameters: [
                        "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                        "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                    ]
                )
                // 边缘羽化：蒙版是低分辨率的，硬边会像剪纸。
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 3])
                .cropped(to: extent.insetBy(dx: -8, dy: -8))
            let blurred = result.applyingFilter(
                "CIGaussianBlur",
                parameters: [kCIInputRadiusKey: 14]
            )
            result = result.applyingFilter(
                "CIBlendWithMask",
                parameters: [
                    kCIInputBackgroundImageKey: blurred,
                    kCIInputMaskImageKey: fullMask
                ]
            )
            // 模糊会把画面往外“晕”出十几像素，不加裁切会在小窗四周留一圈光晕。
            .cropped(to: extent)
        }

        if effects.beautify {
            // 磨皮：降噪把肤色里细小的起伏抹平，再按 7:3 和原图混回去——
            // 全用降噪图会连眼睛、发丝一起糊掉。
            let smoothed = result.applyingFilter(
                "CINoiseReduction",
                parameters: [
                    "inputNoiseLevel": 0.04,
                    kCIInputSharpnessKey: 0.4
                ]
            )
            let smoothedWeight = smoothed.applyingFilter(
                "CIColorMatrix",
                parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.7)]
            )
            result = smoothedWeight.composited(over: result)
        }

        return result
    }

    /// 画鼠标效果，顺序照飞书：鼠标高亮 → 点击效果 → 指针本身（指针永远在最上面）。
    private func drawPointerEffects(
        clicks: [ClickMark],
        cursor: CursorMark?,
        in buffer: CVPixelBuffer,
        width: Int,
        height: Int,
        pixelsPerPoint: CGFloat
    ) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                  data: base,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return }

        let scale = max(0.25, pixelsPerPoint)

        if let cursor {
            // 鼠标高亮：指针下面一个淡淡的黑圆
            fillDisk(
                in: context, height: height, center: cursor.point,
                radius: PointerStyle.highlightRadius * scale,
                red: 0, green: 0, blue: 0, alpha: PointerStyle.highlightAlpha
            )
        }

        let duration = MouseClickTracker.highlightDuration
        for mark in clicks {
            // 这一帧显示的时刻早于点击：点击还没发生，不画
            guard mark.age >= 0 else { continue }
            let progress = min(1, mark.age / duration)
            let grown = min(1, progress / PointerStyle.clickGrowthShare)
            let radius = (PointerStyle.clickRadiusFrom
                + (PointerStyle.clickRadiusTo - PointerStyle.clickRadiusFrom) * grown) * scale
            let fading = max(0, 1 - (progress - PointerStyle.clickGrowthShare) / (1 - PointerStyle.clickGrowthShare))
            let alpha = PointerStyle.clickAlpha * fading
            guard alpha > 0.005 else { continue }
            fillDisk(
                in: context, height: height, center: mark.point, radius: radius,
                red: PointerStyle.clickRed, green: PointerStyle.clickGreen, blue: PointerStyle.clickBlue, alpha: alpha
            )
        }

        if let cursor {
            // 最后画指针。画面里坐标的原点在左上，位图上下文的原点在左下，纵向翻一下。
            let left = cursor.point.x - cursor.hotSpot.x
            let top = cursor.point.y - cursor.hotSpot.y
            let rect = CGRect(
                x: left,
                y: CGFloat(height) - top - cursor.size.height,
                width: cursor.size.width,
                height: cursor.size.height
            )
            // 尺寸正好和图像的像素数一样就一个像素对一个像素地放，不做平滑（和系统自己画的一样清楚）
            let exact = abs(cursor.size.width - CGFloat(cursor.image.width)) < 0.01
                && abs(cursor.size.height - CGFloat(cursor.image.height)) < 0.01
            context.interpolationQuality = exact ? .none : .high
            context.draw(cursor.image, in: rect)
        }
    }

    /// 在画面上画一个实心圆。`center` 是左上原点的像素坐标。
    private func fillDisk(
        in context: CGContext,
        height: Int,
        center: CGPoint,
        radius: CGFloat,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat,
        alpha: CGFloat
    ) {
        let centerY = CGFloat(height) - center.y
        let rect = CGRect(x: center.x - radius, y: centerY - radius, width: radius * 2, height: radius * 2)
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: alpha))
        context.fillEllipse(in: rect)
    }
}
