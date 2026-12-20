import AppKit

/// 马赛克 / 模糊的预览图（确认台和编辑器用）：从原图裁出那一块，交给 AnnotationRedactionRenderer 处理，
/// 结果按原图分辨率缓存。保存出图走 AnnotationDrawing，算法是同一个，预览和成品一致。
enum RedactionImageProcessor {
    private static let maximumCachedPreviewCost = 12 * 1024 * 1024

    nonisolated(unsafe) private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 8
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func previewImage(
        source: NSImage,
        tool: AnnotationTool,
        density: CGFloat,
        normalizedBounds: CGRect,
        originalImageSize: CGSize,
        allowsCaching: Bool = true,
        pixelsPerPoint: CGFloat = 1
    ) -> NSImage? {
        guard tool.isRedactionTool else { return nil }
        guard let sourceImage = source.bestCGImage() else { return nil }
        // source 和标注所依据的原图分辨率不一样时，「1 点等于几个像素」要按比例换算
        let scale = redactionScale(sourceImage: sourceImage, originalImageSize: originalImageSize)
        return previewImageFromCGImage(
            source: sourceImage,
            tool: tool,
            density: density,
            normalizedBounds: normalizedBounds,
            pixelsPerPoint: pixelsPerPoint * scale,
            allowsCaching: allowsCaching
        )
    }

    /// - Parameter pixelsPerPoint: source 里 1 点等于几个像素
    static func previewImageFromCGImage(
        source: CGImage,
        tool: AnnotationTool,
        density: CGFloat,
        normalizedBounds: CGRect,
        pixelsPerPoint: CGFloat = 1,
        allowsCaching: Bool = true
    ) -> NSImage? {
        guard tool.isRedactionTool else { return nil }
        guard let cropRect = pixelRect(for: normalizedBounds, in: source) else { return nil }

        let quantizedDensity = Int((density * 100).rounded())
        let cacheKey = [
            "cg-\(source.width)x\(source.height)",
            tool.rawValue,
            "\(quantizedDensity)",
            "\(Int((pixelsPerPoint * 1000).rounded()))",
            "\(Int(cropRect.minX))",
            "\(Int(cropRect.minY))",
            "\(Int(cropRect.width))",
            "\(Int(cropRect.height))"
        ].joined(separator: "-") as NSString
        if allowsCaching, let cachedImage = cache.object(forKey: cacheKey) {
            return cachedImage
        }

        let image: NSImage? = autoreleasepool {
            guard let output = AnnotationRedactionRenderer.process(
                source: source,
                tool: tool,
                targetRect: cropRect,
                density: density,
                pixelsPerPoint: pixelsPerPoint
            ) else {
                return nil
            }
            return NSImage(cgImage: output, size: CGSize(width: output.width, height: output.height))
        }

        if allowsCaching, let image {
            let cost = image.pixelCost
            if cost <= maximumCachedPreviewCost {
                cache.setObject(image, forKey: cacheKey, cost: cost)
            }
        }
        return image
    }

    static func removeAllCachedPreviewImages() {
        cache.removeAllObjects()
    }

    private static func pixelRect(for normalizedBounds: CGRect, in image: CGImage) -> CGRect? {
        let fullRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = CGRect(
            x: normalizedBounds.minX * fullRect.width,
            y: normalizedBounds.minY * fullRect.height,
            width: normalizedBounds.width * fullRect.width,
            height: normalizedBounds.height * fullRect.height
        )
        let cropRect = AnnotationRedactionRenderer.wholePixelRect(rect).intersection(fullRect)
        guard cropRect.width >= 1, cropRect.height >= 1 else { return nil }
        return cropRect
    }

    private static func redactionScale(sourceImage: CGImage, originalImageSize: CGSize) -> CGFloat {
        guard originalImageSize.width > 0, originalImageSize.height > 0 else { return 1 }

        let scaleX = CGFloat(sourceImage.width) / originalImageSize.width
        let scaleY = CGFloat(sourceImage.height) / originalImageSize.height
        let scale = (scaleX + scaleY) / 2
        return scale.isFinite ? max(scale, 0.01) : 1
    }
}

private extension NSImage {
    func bestCGImage() -> CGImage? {
        var proposedRect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
    }

    var pixelCost: Int {
        guard let image = bestCGImage() else { return 0 }
        return image.bytesPerRow * image.height
    }
}
