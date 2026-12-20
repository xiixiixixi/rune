import AppKit
import SwiftUI

@MainActor
@Observable
final class EditorModel {
    var sourceImage: CGImage?
    var sourceURL: URL?
    var previewImage: NSImage?
    var imageSize: CGSize = .zero
    var config = BeautifierConfig.default
    var toastMessage: String?

    // Annotation state
    var items: [AnnotationItem] = []
    var draftItem: AnnotationItem?
    var selectedItemIDs: Set<AnnotationItem.ID> = []
    var selectedItemID: AnnotationItem.ID? {
        get {
            selectedItemIDs.count == 1 ? selectedItemIDs.first : nil
        }
        set {
            if let newValue {
                selectedItemIDs = [newValue]
            } else {
                selectedItemIDs = []
            }
        }
    }
    var editingTextItemID: AnnotationItem.ID?
    var isTextPlacementArmed = false
    var selectionRect: CGRect?
    // 截图编辑最常见的第一步是圈出重点；默认直接进入矩形标注，
    // 也让右侧属性面板打开时就有可调内容，而不是一整块空白。
    var selectedTool: AnnotationTool = .rectangle
    var selectedSwatch: AnnotationSwatch = .red
    var strokeWidth: CGFloat = 4
    // 马赛克 / 模糊的「密度」默认 99 %：飞书滑杆不动时就是 99 %
    var redactionDensity: CGFloat = AnnotationRedactionStrength.defaultDensity(for: .pixelate)

    var textFontName: String = AnnotationTextMetrics.defaultFontName
    var textFontSize: CGFloat = 24
    var textIsBold: Bool = false
    var textIsItalic: Bool = false
    var textIsUnderline: Bool = false
    var textAlignment: NSTextAlignment = .left

    var isCropping = false
    var cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    var hasCrop: Bool { cropRect != CGRect(x: 0, y: 0, width: 1, height: 1) }
    func resetCrop() { cropRect = CGRect(x: 0, y: 0, width: 1, height: 1) }

    private var interaction: AnnotationInteraction?
    var history = AnnotationHistory()
    private var nextNumberedCircleValue = 1
    private let minimumItemSize: CGFloat = 0.006
    private(set) var statePath = AnnotationToolState.idle.path(for: .rectangle)

    /// M1 §4 异步加载：代次令牌，每次 loadImage 自增；后台解码完成时若代次不匹配则丢弃结果。
    private var loadGeneration = 0

    // Config undo/redo
    private var configPast: [BeautifierConfig] = []
    private var configFuture: [BeautifierConfig] = []

    var canUndo: Bool { history.canUndo || !configPast.isEmpty }
    var canRedo: Bool { history.canRedo || !configFuture.isEmpty }

    var itemIDs: [AnnotationItem.ID] { items.map(\.id) }
    var selectionCount: Int { selectedItemIDs.count }

    var isTransformingExistingAnnotation: Bool {
        switch interaction {
        case .moving, .movingSelection, .resizing:
            true
        case .drawing, .selecting, .none:
            false
        }
    }

    var inspectedTool: AnnotationTool? {
        selectedItem?.tool ?? selectedItems.first?.tool ?? (selectedTool.createsAnnotation ? selectedTool : nil)
    }

    var isStrokeStyleAvailable: Bool {
        if selectedItems.isEmpty {
            return inspectedTool != .numberedCircle
        }
        return selectedItems.contains { $0.tool != .numberedCircle }
    }

    var isRedactionStyleAvailable: Bool {
        if selectedItems.isEmpty {
            return inspectedTool.map { $0.usesRedactionStrength } == true
        }
        return selectedItems.contains { $0.tool.usesRedactionStrength }
    }

    var isTextStyleAvailable: Bool {
        selectedTool == .text || selectedTextItem != nil
    }

    // MARK: - Load

    /// M1 §4 异步加载：先 ImageIO 512px 缩略图快速显示，再后台解码全分辨率图。
    /// 旧任务通过 loadGeneration 失效（连续打开多张图时，后完成的旧任务不覆盖新界面）。
    func loadImage(from url: URL) {
        let rawURL = CaptureOrchestrator.resolveRawSource(for: url)
        sourceURL = rawURL
        loadGeneration += 1
        let generation = loadGeneration

        // 重置状态
        config = AppPreferences.defaultBeautifierConfig
        items = []
        draftItem = nil
        selectedItemIDs = []
        editingTextItemID = nil
        isTextPlacementArmed = selectedTool == .text
        selectionRect = nil
        interaction = nil
        nextNumberedCircleValue = 1
        textFontSize = 24
        history.reset()
        RedactionImageProcessor.removeAllCachedPreviewImages()
        statePath = AnnotationToolState.idle.path(for: selectedTool)

        // 1. 同步生成 512px 缩略图（ImageIO 降采样，很快），立即显示，避免界面空白/冻结
        guard let source = CGImageSourceCreateWithURL(rawURL as CFURL, nil) else { return }
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let pixelWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber {
            textFontSize = AnnotationTextMetrics.defaultCaptureFontSize(imagePixelWidth: CGFloat(truncating: pixelWidth))
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            previewImage = NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
        }

        // 2. 后台解码全分辨率图（5K 同步解码会卡主线程）
        Task { [weak self] in
            let fullImage = await Task.detached { () -> CGImage? in
                guard let src = CGImageSourceCreateWithURL(rawURL as CFURL, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(src, 0, nil)
            }.value
            guard let self, self.loadGeneration == generation else { return }  // 旧任务失效
            guard let fullImage else { return }
            self.sourceImage = fullImage
            self.imageSize = CGSize(width: fullImage.width, height: fullImage.height)
            // 全图就绪后，previewImage 升级为全分辨率（缩略图只是过渡）
            self.previewImage = NSImage(cgImage: fullImage, size: NSSize(width: fullImage.width, height: fullImage.height))
        }
    }

    // MARK: - Config Updates

    func updateConfig(_ update: (inout BeautifierConfig) -> Void) {
        configPast.append(config)
        if configPast.count > 50 { configPast.removeFirst() }
        configFuture.removeAll()
        update(&config)
    }

    // MARK: - Undo / Redo

    func undo() {
        if let restoredItems = history.undo(current: items) {
            items = restoredItems
            selectedItemIDs = []
            editingTextItemID = nil
            draftItem = nil
            interaction = nil
            selectionRect = nil
            syncNextNumberedCircleValue()
            statePath = AnnotationToolState.idle.path(for: selectedTool)
        } else if let prev = configPast.popLast() {
            configFuture.insert(config, at: 0)
            config = prev
        }
    }

    func redo() {
        if let restoredItems = history.redo(current: items) {
            items = restoredItems
            selectedItemIDs = []
            editingTextItemID = nil
            draftItem = nil
            interaction = nil
            selectionRect = nil
            syncNextNumberedCircleValue()
            statePath = AnnotationToolState.idle.path(for: selectedTool)
        } else if !configFuture.isEmpty {
            let next = configFuture.removeFirst()
            configPast.append(config)
            config = next
        }
    }

    // MARK: - Interaction Pipeline

    func beginInteraction(at location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) {
        let isExtendingSelection = isMultiSelectionModifierPressed

        guard let point = normalizedPoint(location, in: imageFrame, boundedBy: boundaryFrame, clamped: false) else {
            if !isExtendingSelection { clearSelection() }
            return
        }

        if selectedTool == .select {
            if beginSelectionInteraction(at: point, in: imageFrame, preservingSelectedTool: true, extendingSelection: isExtendingSelection) { return }
            beginMarqueeSelection(at: point, extendingSelection: isExtendingSelection)
            return
        }

        if beginSelectionInteraction(at: point, in: imageFrame, preservingSelectedTool: false, extendingSelection: isExtendingSelection) { return }

        selectedItemIDs = []
        editingTextItemID = nil
        selectionRect = nil
        guard selectedTool != .text || isTextPlacementArmed else {
            interaction = nil
            statePath = AnnotationToolState.idle.path(for: selectedTool)
            return
        }

        beginDraftItem(at: point, within: annotationBounds(for: imageFrame, boundaryFrame: boundaryFrame), imageFrame: imageFrame)
    }

    func updateInteraction(to location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) {
        guard let interaction,
              let point = normalizedPoint(location, in: imageFrame, boundedBy: boundaryFrame, clamped: true) else { return }
        let allowedBounds = annotationBounds(for: imageFrame, boundaryFrame: boundaryFrame)

        switch interaction {
        case .drawing(let startPoint):
            updateDraftItem(from: startPoint, to: point, within: allowedBounds, imageFrame: imageFrame, lockAspectRatio: isAspectRatioLocked)
        case .moving(let id, let startPoint, let originalItem):
            let delta = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
            updateItem(id: id, item: originalItem.offsetBy(clampedDelta(delta, for: originalItem.bounds, within: allowedBounds)))
        case .movingSelection(let ids, let startPoint, let originalItems):
            let delta = CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
            let cd = clampedDelta(delta, for: groupBounds(for: originalItems), within: allowedBounds)
            for item in originalItems where ids.contains(item.id) {
                updateItem(id: item.id, item: item.offsetBy(cd))
            }
        case .resizing(let id, let handle, let originalItem):
            updateItem(id: id, item: resizedItem(originalItem, handle: handle, to: point, lockAspectRatio: isAspectRatioLocked))
        case .selecting(let startPoint, let originalSelection, let extendsSelection):
            updateMarqueeSelection(from: startPoint, to: point, originalSelection: originalSelection, extendsSelection: extendsSelection)
        }
    }

    func endInteraction(at location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) {
        defer { interaction = nil }

        guard let interaction,
              let point = normalizedPoint(location, in: imageFrame, boundedBy: boundaryFrame, clamped: true) else {
            draftItem = nil
            return
        }
        let allowedBounds = annotationBounds(for: imageFrame, boundaryFrame: boundaryFrame)

        switch interaction {
        case .drawing(let startPoint):
            updateDraftItem(from: startPoint, to: point, within: allowedBounds, imageFrame: imageFrame, lockAspectRatio: isAspectRatioLocked)

            guard let item = draftItem,
                  item.isRenderable(
                    minimumSize: item.tool == .text ? 0.00001 : minimumItemSize,
                    allowEmptyText: item.tool == .text
                  ) else {
                draftItem = nil
                statePath = AnnotationToolState.idle.path(for: selectedTool)
                return
            }

            history.push(items)
            items.append(item)
            selectedItemID = item.id
            editingTextItemID = item.tool == .text ? item.id : nil
            if item.tool == .text {
                isTextPlacementArmed = false
            } else if item.tool == .numberedCircle {
                nextNumberedCircleValue += 1
            }
            draftItem = nil

        case .moving, .movingSelection, .resizing:
            break

        case .selecting(let startPoint, let originalSelection, let extendsSelection):
            updateMarqueeSelection(from: startPoint, to: point, originalSelection: originalSelection, extendsSelection: extendsSelection)
            selectionRect = nil
        }

        statePath = AnnotationToolState.idle.path(for: selectedTool)
    }

    // MARK: - Tool Actions

    func selectTool(_ tool: AnnotationTool) {
        selectedTool = tool
        editingTextItemID = nil
        isTextPlacementArmed = tool == .text
        statePath = AnnotationToolState.idle.path(for: tool)
    }

    func setSwatch(_ swatch: AnnotationSwatch) {
        selectedSwatch = swatch
        if !selectedItemIDs.isEmpty {
            history.push(items)
            updateSelectedItems { item in item.swatch = swatch }
        }
        if var d = draftItem { d.swatch = swatch; draftItem = d }
    }

    func setStrokeWidth(_ strokeWidth: CGFloat) {
        self.strokeWidth = strokeWidth
        if !selectedItemIDs.isEmpty {
            history.push(items)
            updateSelectedItems { item in item.strokeWidth = strokeWidth }
        }
        if var d = draftItem { d.strokeWidth = strokeWidth; draftItem = d }
    }

    func setRedactionDensity(_ density: CGFloat) {
        redactionDensity = density
        // 飞书同款：调过的强度记下来，下次新建马赛克 / 模糊 / 高亮 / 聚光就用这个值
        if let tool = inspectedTool, tool.usesRedactionStrength {
            AnnotationRedactionStrength.rememberDensity(density, for: tool)
        }
        if !selectedItemIDs.isEmpty {
            history.push(items)
            updateSelectedItems { item in item.redactionDensity = density }
        }
        if var d = draftItem { d.redactionDensity = density; draftItem = d }
    }

    func deleteSelectedAnnotation() {
        guard !selectedItemIDs.isEmpty else { return }
        history.push(items)
        items.removeAll { selectedItemIDs.contains($0.id) }
        selectedItemIDs = []
        editingTextItemID = nil
        isTextPlacementArmed = false
        interaction = nil
        draftItem = nil
        selectionRect = nil
        syncNextNumberedCircleValue()
        statePath = AnnotationToolState.idle.path(for: selectedTool)
    }

    func selectAllAnnotations() {
        guard !items.isEmpty else { return }
        selectedItemIDs = Set(items.map(\.id))
        editingTextItemID = nil
        isTextPlacementArmed = false
        interaction = nil
        draftItem = nil
        selectionRect = nil
        selectedTool = .select
        statePath = AnnotationToolState.idle.path(for: selectedTool)
    }

    func clearAnnotations() {
        guard !items.isEmpty else { return }
        history.push(items)
        items.removeAll()
        selectedItemIDs = []
        editingTextItemID = nil
        draftItem = nil
        nextNumberedCircleValue = 1
    }

    func setText(_ text: String, for id: AnnotationItem.ID) {
        updateItem(id: id) { item in item.text = text }
    }

    func text(for id: AnnotationItem.ID) -> String {
        items.first(where: { $0.id == id })?.text ?? ""
    }

    func setTextViewContentSize(_ size: CGSize, for id: AnnotationItem.ID, imageFrame: CGRect, allowedBounds: CGRect) {
        guard interaction == nil else { return }
        guard imageFrame.width > 0, imageFrame.height > 0,
              allowedBounds.width > 0, allowedBounds.height > 0,
              let item = items.first(where: { $0.id == id && $0.tool == .text }) else { return }
        let normalizedWidth = size.width / imageFrame.width
        let normalizedHeight = size.height / imageFrame.height
        let minW = minimumTextWidthForOneGlyph(lineHeight: item.textLineHeight, imageFrame: imageFrame)
        // 输入变长时保留首字锚点，靠边只预留一个字和首行的空间。
        let minimumWidth = min(minW, allowedBounds.width)
        let minimumHeight = min(item.textLineHeight, allowedBounds.height)
        let x = min(max(item.rect.origin.x, allowedBounds.minX), allowedBounds.maxX - minimumWidth)
        let y = min(max(item.rect.origin.y, allowedBounds.minY), allowedBounds.maxY - minimumHeight)
        let availableWidth = max(0, allowedBounds.maxX - x)
        let availableHeight = max(0, allowedBounds.maxY - y)
        let nextRect = CGRect(
            x: x,
            y: y,
            width: min(max(normalizedWidth, minW), availableWidth),
            height: min(max(normalizedHeight, item.textLineHeight), availableHeight)
        )
        // AppKit 测量结果会在视图刷新后再次上报；同尺寸不写回，避免反复布局。
        guard abs(nextRect.minX - item.rect.minX) * imageFrame.width > 0.25
                || abs(nextRect.minY - item.rect.minY) * imageFrame.height > 0.25
                || abs(nextRect.width - item.rect.width) * imageFrame.width > 0.25
                || abs(nextRect.height - item.rect.height) * imageFrame.height > 0.25 else { return }
        updateItem(id: id) { $0.rect = nextRect }
    }

    func commitTextEditing() {
        guard let editingTextItemID else { return }
        if let item = items.first(where: { $0.id == editingTextItemID }),
           item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            items.removeAll { $0.id == editingTextItemID }
            selectedItemIDs.remove(editingTextItemID)
        }
        self.editingTextItemID = nil
        if selectedTool == .text {
            isTextPlacementArmed = true
        }
    }

    func hoveredAnnotation(at location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) -> AnnotationItem? {
        guard let point = normalizedPoint(location, in: imageFrame, boundedBy: boundaryFrame, clamped: false) else { return nil }
        return hitTest(point)
    }

    func containsInteractionPoint(_ location: CGPoint, imageFrame: CGRect, boundaryFrame: CGRect) -> Bool {
        normalizedPoint(location, in: imageFrame, boundedBy: boundaryFrame, clamped: false) != nil
    }

    // MARK: - Text Style

    var selectedTextFontSize: CGFloat {
        get {
            guard let item = selectedTextItem else { return textFontSize }
            return AnnotationTextMetrics.renderedFontSize(lineHeight: item.textLineHeight, imagePixelHeight: imageSize.height).rounded()
        }
        set { setTextFontSize(newValue) }
    }

    var selectedTextFontName: String {
        get { selectedTextItem?.fontName ?? textFontName }
        set { setTextFontName(newValue) }
    }

    var selectedTextIsBold: Bool {
        get { selectedTextItem?.isBold ?? textIsBold }
        set { setTextBold(newValue) }
    }

    var selectedTextIsItalic: Bool {
        get { selectedTextItem?.isItalic ?? textIsItalic }
        set { setTextItalic(newValue) }
    }

    var selectedTextIsUnderline: Bool {
        get { selectedTextItem?.isUnderline ?? textIsUnderline }
        set { setTextUnderline(newValue) }
    }

    var selectedTextAlignment: NSTextAlignment {
        get { selectedTextItem?.textAlignment ?? textAlignment }
        set { setTextAlignment(newValue) }
    }

    private var selectedTextItem: AnnotationItem? {
        guard let selectedItemID else { return nil }
        return items.first { $0.id == selectedItemID && $0.tool == .text }
    }

    private func setTextFontSize(_ pointSize: CGFloat) {
        let clamped = max(pointSize, AnnotationTextMetrics.minimumFontSize)
        textFontSize = clamped
        guard let selectedItemID, selectedTextItem != nil else { return }
        guard imageSize.height > 0 else { return }
        let newLineHeight = clamped / (imageSize.height * AnnotationTextMetrics.fontScale)
        history.push(items)
        updateItem(id: selectedItemID) { item in item.textLineHeight = newLineHeight }
    }

    private func setTextFontName(_ name: String) {
        textFontName = name
        guard let selectedItemID, selectedTextItem != nil else { return }
        history.push(items)
        updateItem(id: selectedItemID) { item in item.fontName = name }
    }

    private func setTextBold(_ bold: Bool) {
        textIsBold = bold
        guard let selectedItemID, selectedTextItem != nil else { return }
        history.push(items)
        updateItem(id: selectedItemID) { item in item.isBold = bold }
    }

    private func setTextItalic(_ italic: Bool) {
        textIsItalic = italic
        guard let selectedItemID, selectedTextItem != nil else { return }
        history.push(items)
        updateItem(id: selectedItemID) { item in item.isItalic = italic }
    }

    private func setTextUnderline(_ underline: Bool) {
        textIsUnderline = underline
        guard let selectedItemID, selectedTextItem != nil else { return }
        history.push(items)
        updateItem(id: selectedItemID) { item in item.isUnderline = underline }
    }

    private func setTextAlignment(_ alignment: NSTextAlignment) {
        textAlignment = alignment
        guard let selectedItemID, selectedTextItem != nil else { return }
        history.push(items)
        updateItem(id: selectedItemID) { item in item.textAlignment = alignment }
    }

    // MARK: - Paste Image Overlay

    func pasteImageOverlay() {
        let pb = NSPasteboard.general
        guard let nsImage = pb.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage else { return }
        var rect = CGRect(origin: .zero, size: nsImage.size)
        guard let pastedCGImage = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let source = sourceImage else { return }

        let srcW = CGFloat(source.width)
        let srcH = CGFloat(source.height)
        let pasteW = CGFloat(pastedCGImage.width)
        let pasteH = CGFloat(pastedCGImage.height)

        let scale = min(1.0, min(srcW * 0.8 / pasteW, srcH * 0.8 / pasteH))
        let drawW = pasteW * scale
        let drawH = pasteH * scale
        let drawX = (srcW - drawW) / 2
        let drawY = (srcH - drawH) / 2

        let colorSpace = source.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: Int(srcW), height: Int(srcH),
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }

        ctx.draw(source, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        ctx.draw(pastedCGImage, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))

        guard let composited = ctx.makeImage() else { return }
        sourceImage = composited
        previewImage = NSImage(cgImage: composited, size: NSSize(width: composited.width, height: composited.height))
    }

    // MARK: - Render

    func renderFinal() -> CGImage? {
        guard let image = sourceImage else { return nil }
        let cropped = hasCrop ? cropImage(image) : image
        let remappedAnnotations = hasCrop ? items.map { $0.remapped(from: cropRect) } : items
        return BeautifierRenderer.render(image: cropped, config: config, annotations: remappedAnnotations)
    }

    private func cropImage(_ image: CGImage) -> CGImage {
        let x = Int(cropRect.origin.x * CGFloat(image.width))
        let y = Int(cropRect.origin.y * CGFloat(image.height))
        let w = Int(cropRect.width * CGFloat(image.width))
        let h = Int(cropRect.height * CGFloat(image.height))
        let pixelRect = CGRect(x: x, y: y, width: max(1, w), height: max(1, h))
        return image.cropping(to: pixelRect) ?? image
    }

    func saveConfigAsDefault() {
        AppPreferences.defaultBeautifierConfig = config
        toastMessage = "已保存为默认设置"
    }

    // MARK: - Private Interaction Helpers

    private func beginSelectionInteraction(at point: CGPoint, in imageFrame: CGRect, preservingSelectedTool: Bool, extendingSelection: Bool) -> Bool {
        if !extendingSelection,
           let sel = selectedItem,
           sel.tool != .text,
           let resizeHandle = hitTestResizeHandle(point, in: imageFrame, item: sel) {
            applyStyleFromItem(sel, updateSelectedTool: !preservingSelectedTool)
            draftItem = nil
            history.push(items)
            interaction = .resizing(id: sel.id, handle: resizeHandle, originalItem: sel)
            statePath = AnnotationToolState.resizing.path(for: selectedTool)
            return true
        }

        guard let item = hitTest(point) else { return false }

        if extendingSelection {
            toggleSelection(of: item, preservingSelectedTool: preservingSelectedTool)
            draftItem = nil
            interaction = nil
            statePath = AnnotationToolState.idle.path(for: selectedTool)
            return true
        }

        let shouldPreserveMultipleSelection = selectedItemIDs.count > 1 && selectedItemIDs.contains(item.id)
        let shouldBeginTextEditing = item.tool == .text && selectedItemID == item.id && editingTextItemID != item.id

        if !shouldPreserveMultipleSelection { selectedItemID = item.id }

        applyStyleFromItem(item, updateSelectedTool: !preservingSelectedTool)
        draftItem = nil
        history.push(items)

        if shouldBeginTextEditing {
            editingTextItemID = item.id
            interaction = nil
            statePath = AnnotationToolState.idle.path(for: selectedTool)
            return true
        }

        editingTextItemID = nil

        if shouldPreserveMultipleSelection {
            interaction = .movingSelection(ids: selectedItemIDs, startPoint: point, originalItems: selectedItems)
            statePath = AnnotationToolState.translating.path(for: selectedTool)
        } else if item.tool != .text, let resizeHandle = hitTestResizeHandle(point, in: imageFrame, item: item) {
            interaction = .resizing(id: item.id, handle: resizeHandle, originalItem: item)
            statePath = AnnotationToolState.resizing.path(for: selectedTool)
        } else if isOptionPressed {
            let duplicate = AnnotationItem(
                tool: item.tool, rect: item.rect, points: item.points,
                swatch: item.swatch, strokeWidth: item.strokeWidth,
                redactionDensity: item.redactionDensity, text: item.text,
                textLineHeight: item.textLineHeight, fontName: item.fontName,
                isBold: item.isBold, isItalic: item.isItalic,
                isUnderline: item.isUnderline, textAlignment: item.textAlignment
            )
            items.append(duplicate)
            selectedItemID = duplicate.id
            interaction = .moving(id: duplicate.id, startPoint: point, originalItem: duplicate)
            statePath = AnnotationToolState.translating.path(for: selectedTool)
        } else {
            interaction = .moving(id: item.id, startPoint: point, originalItem: item)
            statePath = AnnotationToolState.translating.path(for: selectedTool)
        }

        return true
    }

    private func beginMarqueeSelection(at point: CGPoint, extendingSelection: Bool) {
        editingTextItemID = nil
        isTextPlacementArmed = false
        draftItem = nil
        selectionRect = CGRect(origin: point, size: .zero)
        interaction = .selecting(startPoint: point, originalSelection: extendingSelection ? selectedItemIDs : [], extendsSelection: extendingSelection)
        statePath = AnnotationToolState.drawing.path(for: selectedTool)
    }

    private func clearSelection() {
        selectedItemIDs = []
        editingTextItemID = nil
        isTextPlacementArmed = false
        interaction = nil
        draftItem = nil
        selectionRect = nil
        statePath = AnnotationToolState.idle.path(for: selectedTool)
    }

    private func beginDraftItem(at point: CGPoint, within allowedBounds: CGRect, imageFrame: CGRect) {
        let textLineHeight: CGFloat = imageSize.height > 0
            ? textFontSize / (imageSize.height * AnnotationTextMetrics.fontScale)
            : AnnotationTextMetrics.defaultNormalizedLineHeight
        let itemRect: CGRect
        switch selectedTool {
        case .select: return
        case .text: itemRect = defaultTextRect(at: point, lineHeight: textLineHeight, within: allowedBounds, imageFrame: imageFrame)
        case .numberedCircle: itemRect = AnnotationNumberedCircleMetrics.defaultRect(centeredAt: point, imageSize: imageSize, within: allowedBounds)
        case .tag: itemRect = AnnotationTagMetrics.defaultRect(anchor: point, imageSize: imageSize)
        case .watermark: itemRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        case .rectangle, .filledRectangle, .ellipse, .highlight, .line, .arrow, .freehand, .pixelate, .blur, .spotlight:
            itemRect = CGRect(origin: point, size: .zero)
        }
        let itemText = selectedTool == .numberedCircle
            ? "\(nextNumberedCircleValue)"
            : (selectedTool == .watermark ? AnnotationWatermarkMetrics.defaultText() : "")
        // 标签和水印的字号固定（飞书没有字号选项）：标签 16 像素、水印 13 像素
        let itemLineHeight: CGFloat
        switch selectedTool {
        case .watermark: itemLineHeight = AnnotationWatermarkMetrics.normalizedLineHeight(imagePixelHeight: imageSize.height)
        case .tag: itemLineHeight = AnnotationTagMetrics.normalizedLineHeight(imagePixelHeight: imageSize.height)
        default: itemLineHeight = textLineHeight
        }

        draftItem = AnnotationItem(
            tool: selectedTool, rect: itemRect, points: initialPoints(for: selectedTool, at: point),
            swatch: selectedSwatch, strokeWidth: strokeWidth,
            redactionDensity: draftRedactionDensity,
            text: itemText,
            textLineHeight: itemLineHeight,
            fontName: textFontName,
            isBold: textIsBold, isItalic: textIsItalic, isUnderline: textIsUnderline, textAlignment: textAlignment
        )
        interaction = .drawing(startPoint: point)
        statePath = AnnotationToolState.drawing.path(for: selectedTool)
    }

    /// 新建标注的强度：水印 = 不透明度 30 %，聚光 / 高亮 = 50 %（都是飞书的默认档）；马赛克 / 模糊跟着「密度」滑杆
    private var draftRedactionDensity: CGFloat {
        switch selectedTool {
        case .watermark: AnnotationWatermarkMetrics.opacity
        case .spotlight, .highlight: AnnotationSpotlightMetrics.defaultOpacity
        default: redactionDensity
        }
    }

    private func updateDraftItem(from startPoint: CGPoint, to point: CGPoint, within allowedBounds: CGRect, imageFrame: CGRect, lockAspectRatio: Bool) {
        guard var draftItem else { return }
        switch selectedTool {
        case .select: break
        case .line:
            draftItem.points = [startPoint, point]
            draftItem.rect = boundingRect(for: draftItem.points)
        case .arrow:
            draftItem.points = [startPoint, midpoint(startPoint, point), point]
            draftItem.rect = boundingRect(for: draftItem.points)
        case .freehand:
            draftItem.points = freehandPoints(adding: point, to: draftItem.points)
            draftItem.rect = boundingRect(for: draftItem.points)
        case .numberedCircle:
            draftItem.rect = AnnotationNumberedCircleMetrics.defaultRect(centeredAt: startPoint, imageSize: imageSize, within: allowedBounds)
        case .tag:
            draftItem.rect = AnnotationTagMetrics.defaultRect(anchor: startPoint, imageSize: imageSize, text: draftItem.text)
            draftItem.points = [startPoint]
        case .watermark:
            break   // 水印铺满整图，点击即成型，不跟随拖拽变化
        case .rectangle, .filledRectangle, .ellipse, .highlight, .pixelate, .blur, .spotlight:
            let aspectRatio = selectedTool.supportsAspectLock && lockAspectRatio ? squareAspectRatio : nil
            draftItem.rect = rect(from: startPoint, to: point, aspectRatio: aspectRatio)
        case .text:
            draftItem.rect = defaultTextRect(at: startPoint, lineHeight: draftItem.textLineHeight, within: allowedBounds, imageFrame: imageFrame)
        }
        self.draftItem = draftItem
    }

    private func updateMarqueeSelection(from startPoint: CGPoint, to point: CGPoint, originalSelection: Set<AnnotationItem.ID>, extendsSelection: Bool) {
        let rect = rect(from: startPoint, to: point).standardized
        selectionRect = rect
        let selectedByMarquee = Set(items.compactMap { item in item.bounds.intersects(rect) ? item.id : nil })
        selectedItemIDs = extendsSelection ? originalSelection.union(selectedByMarquee) : selectedByMarquee
        if let selectedItem { applyStyleFromItem(selectedItem, updateSelectedTool: false) }
    }

    private func hitTest(_ point: CGPoint) -> AnnotationItem? {
        items.reversed().first { item in item.hitTest(point, tolerance: 0.01) }
    }

    private var selectedItem: AnnotationItem? {
        guard let selectedItemID else { return nil }
        return items.first { $0.id == selectedItemID }
    }

    private var selectedItems: [AnnotationItem] {
        items.filter { selectedItemIDs.contains($0.id) }
    }

    private func toggleSelection(of item: AnnotationItem, preservingSelectedTool: Bool) {
        editingTextItemID = nil
        isTextPlacementArmed = false
        selectionRect = nil
        if selectedItemIDs.contains(item.id) { selectedItemIDs.remove(item.id) } else { selectedItemIDs.insert(item.id) }
        if let selectedItem { applyStyleFromItem(selectedItem, updateSelectedTool: !preservingSelectedTool) }
        else if !selectedItemIDs.isEmpty { selectedSwatch = item.swatch; strokeWidth = item.strokeWidth; redactionDensity = item.redactionDensity }
    }

    private func hitTestResizeHandle(_ point: CGPoint, in imageFrame: CGRect, item: AnnotationItem) -> AnnotationResizeHandle? {
        let xTolerance = 14 / max(imageFrame.width, 1)
        let yTolerance = 14 / max(imageFrame.height, 1)
        if item.tool.usesEndpoints {
            let curveXTolerance = 18 / max(imageFrame.width, 1)
            let curveYTolerance = 18 / max(imageFrame.height, 1)
            return AnnotationResizeHandle.handles(for: item.tool).first { handle in
                guard let endpoint = handle.point(in: item) else { return false }
                let xt = handle == .control ? curveXTolerance : xTolerance
                let yt = handle == .control ? curveYTolerance : yTolerance
                return abs(point.x - endpoint.x) <= xt && abs(point.y - endpoint.y) <= yt
            }
        }
        return AnnotationResizeHandle.boxCases.first { handle in
            guard let corner = handle.corner(in: item.bounds) else { return false }
            return abs(point.x - corner.x) <= xTolerance && abs(point.y - corner.y) <= yTolerance
        }
    }

    private func applyStyleFromItem(_ item: AnnotationItem, updateSelectedTool: Bool = true) {
        if updateSelectedTool { selectedTool = item.tool }
        selectedSwatch = item.swatch
        strokeWidth = item.strokeWidth
        redactionDensity = item.redactionDensity
        if item.tool == .text {
            textFontName = item.fontName
            textFontSize = AnnotationTextMetrics.renderedFontSize(lineHeight: item.textLineHeight, imagePixelHeight: imageSize.height).rounded()
            textIsBold = item.isBold
            textIsItalic = item.isItalic
            textIsUnderline = item.isUnderline
            textAlignment = item.textAlignment
        }
    }

    func annotationBounds(for imageFrame: CGRect, boundaryFrame: CGRect) -> CGRect {
        guard imageFrame.width > 0, imageFrame.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(
            x: (boundaryFrame.minX - imageFrame.minX) / imageFrame.width,
            y: (boundaryFrame.minY - imageFrame.minY) / imageFrame.height,
            width: boundaryFrame.width / imageFrame.width,
            height: boundaryFrame.height / imageFrame.height
        )
    }

    private func normalizedPoint(_ location: CGPoint, in imageFrame: CGRect, boundedBy boundaryFrame: CGRect, clamped: Bool) -> CGPoint? {
        guard imageFrame.width > 0, imageFrame.height > 0 else { return nil }
        guard boundaryFrame.width > 0, boundaryFrame.height > 0 else { return nil }
        let point: CGPoint
        if clamped {
            point = CGPoint(
                x: min(max(location.x, boundaryFrame.minX), boundaryFrame.maxX),
                y: min(max(location.y, boundaryFrame.minY), boundaryFrame.maxY)
            )
        } else {
            guard boundaryFrame.contains(location) else { return nil }
            point = location
        }
        return CGPoint(
            x: (point.x - imageFrame.minX) / imageFrame.width,
            y: (point.y - imageFrame.minY) / imageFrame.height
        )
    }

    private var isAspectRatioLocked: Bool { NSEvent.modifierFlags.contains(.shift) }
    private var isOptionPressed: Bool { NSEvent.modifierFlags.contains(.option) }
    private var isMultiSelectionModifierPressed: Bool {
        let flags = NSEvent.modifierFlags
        return flags.contains(.shift) || flags.contains(.command)
    }

    private var squareAspectRatio: CGFloat {
        guard imageSize.width > 0, imageSize.height > 0 else { return 1 }
        return imageSize.height / imageSize.width
    }

    private func rect(from startPoint: CGPoint, to endPoint: CGPoint, aspectRatio: CGFloat? = nil) -> CGRect {
        let adjustedEndPoint: CGPoint
        if let aspectRatio, aspectRatio > 0 {
            adjustedEndPoint = aspectLockedPoint(from: startPoint, to: endPoint, aspectRatio: aspectRatio)
        } else {
            adjustedEndPoint = endPoint
        }
        return CGRect(
            x: min(startPoint.x, adjustedEndPoint.x), y: min(startPoint.y, adjustedEndPoint.y),
            width: abs(adjustedEndPoint.x - startPoint.x), height: abs(adjustedEndPoint.y - startPoint.y)
        ).standardized
    }

    private func aspectLockedPoint(from anchor: CGPoint, to point: CGPoint, aspectRatio: CGFloat) -> CGPoint {
        let deltaX = point.x - anchor.x
        let deltaY = point.y - anchor.y
        let proposedWidth = abs(deltaX)
        let proposedHeight = abs(deltaY)
        guard proposedWidth > 0, proposedHeight > 0 else { return point }
        let width: CGFloat, height: CGFloat
        if proposedWidth / aspectRatio <= proposedHeight { let w = proposedWidth; let h = proposedWidth / aspectRatio; width = w; height = h }
        else { let h = proposedHeight; let w = proposedHeight * aspectRatio; width = w; height = h }
        return CGPoint(x: anchor.x + width * (deltaX < 0 ? -1 : 1), y: anchor.y + height * (deltaY < 0 ? -1 : 1))
    }

    private func resizedItem(_ originalItem: AnnotationItem, handle: AnnotationResizeHandle, to point: CGPoint, lockAspectRatio: Bool) -> AnnotationItem {
        if originalItem.tool.usesEndpoints {
            if originalItem.tool == .arrow, handle == .control {
                return arrowItem(originalItem, draggingCurveHandleTo: point)
            }
            return originalItem.withEndpoint(handle, movedTo: point)
        }
        let originalRect = originalItem.bounds
        let anchor = handle.oppositeCorner(in: originalRect)
        let constrainedPoint = handle.constrainedPoint(point, from: anchor, minimumSize: minimumItemSize)
        let aspectRatio: CGFloat? = originalItem.tool.supportsAspectLock && lockAspectRatio && originalRect.height > 0
            ? originalRect.width / originalRect.height : nil
        return originalItem.resized(to: rect(from: anchor, to: constrainedPoint, aspectRatio: aspectRatio))
    }

    private func arrowItem(_ item: AnnotationItem, draggingCurveHandleTo apex: CGPoint) -> AnnotationItem {
        guard let start = item.points.first, let end = item.points.last else { return item }
        let snappedApex = snappedArrowApex(apex, start: start, end: end)
        let control = AnnotationItem.arrowControlPoint(forApex: snappedApex, start: start, end: end)
        return item.withEndpoint(.control, movedTo: control)
    }

    private func snappedArrowApex(_ apex: CGPoint, start: CGPoint, end: CGPoint) -> CGPoint {
        let sx = max(imageSize.width, 1), sy = max(imageSize.height, 1)
        let ax = apex.x * sx, ay = apex.y * sy
        let startX = start.x * sx, startY = start.y * sy
        let dx = end.x * sx - startX, dy = end.y * sy - startY
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return apex }
        let projection = ((ax - startX) * dx + (ay - startY) * dy) / lengthSquared
        let projX = startX + projection * dx, projY = startY + projection * dy
        let perpendicular = hypot(ax - projX, ay - projY)
        let snapThreshold = max(sqrt(lengthSquared) * 0.06, 6)
        guard perpendicular <= snapThreshold else { return apex }
        return CGPoint(x: projX / sx, y: projY / sy)
    }

    private func initialPoints(for tool: AnnotationTool, at point: CGPoint) -> [CGPoint] {
        switch tool {
        case .select: []
        case .line: [point, point]
        case .arrow: [point, point, point]
        case .freehand: [point]
        case .rectangle, .filledRectangle, .ellipse, .highlight, .numberedCircle, .pixelate, .blur, .spotlight, .text, .watermark: []
        case .tag: [point]
        }
    }

    private func defaultTextRect(at point: CGPoint, lineHeight: CGFloat, within allowedBounds: CGRect, imageFrame: CGRect) -> CGRect {
        let height = lineHeight
        let width = minimumTextWidthForOneGlyph(lineHeight: height, imageFrame: imageFrame)
        // 最多为首字和首行避开边界，不为整段文字框移动点击锚点。
        let minimumWidth = min(width, allowedBounds.width)
        let minimumHeight = min(height, allowedBounds.height)
        let x = min(max(point.x, allowedBounds.minX), allowedBounds.maxX - minimumWidth)
        let y = min(max(point.y, allowedBounds.minY), allowedBounds.maxY - minimumHeight)
        return CGRect(
            x: x,
            y: y,
            width: min(width, max(0, allowedBounds.maxX - x)),
            height: min(height, max(0, allowedBounds.maxY - y))
        )
    }

    private func minimumTextWidthForOneGlyph(lineHeight: CGFloat, imageFrame: CGRect) -> CGFloat {
        let baseline = AnnotationTextMetrics.minimumNormalizedWidth(lineHeight: lineHeight, imageSize: imageSize)
        let outputWidth = imageSize.width > 0
            ? AnnotationTextMetrics.renderedFontSize(lineHeight: lineHeight, imagePixelHeight: imageSize.height) * 1.2 / imageSize.width
            : 0
        let previewWidth = imageFrame.width > 0
            ? AnnotationTextMetrics.viewFontSize(lineHeight: lineHeight, imageFrameHeight: imageFrame.height) * 1.2 / imageFrame.width
            : 0
        return max(baseline, max(outputWidth, previewWidth))
    }

    private func clampedDelta(_ delta: CGPoint, for bounds: CGRect, within allowedBounds: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(delta.x, allowedBounds.minX - bounds.minX), allowedBounds.maxX - bounds.maxX),
            y: min(max(delta.y, allowedBounds.minY - bounds.minY), allowedBounds.maxY - bounds.maxY)
        )
    }

    private func groupBounds(for items: [AnnotationItem]) -> CGRect {
        guard let first = items.first else { return .zero }
        return items.dropFirst().reduce(first.bounds) { bounds, item in bounds.union(item.bounds) }
    }

    func updateItem(id: AnnotationItem.ID, item: AnnotationItem) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index] = item
    }

    func updateItem(id: AnnotationItem.ID, mutate: (inout AnnotationItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[index]
        mutate(&item)
        items[index] = item
    }

    private func updateSelectedItems(mutate: (inout AnnotationItem) -> Void) {
        for index in items.indices where selectedItemIDs.contains(items[index].id) {
            mutate(&items[index])
        }
    }

    private func boundingRect(for points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { rect, point in rect.union(CGRect(origin: point, size: .zero)) }
    }

    private func freehandPoints(adding point: CGPoint, to points: [CGPoint]) -> [CGPoint] {
        guard let last = points.last else { return [point] }
        let minimumSpacing: CGFloat = 0.0015
        guard hypot(point.x - last.x, point.y - last.y) >= minimumSpacing else { return points }
        var updatedPoints = points
        updatedPoints.append(point)
        return updatedPoints
    }

    private func syncNextNumberedCircleValue() {
        let currentMaximum = items.filter { $0.tool == .numberedCircle }.compactMap { Int($0.text) }.max() ?? 0
        nextNumberedCircleValue = currentMaximum + 1
    }

    private func midpoint(_ lhs: CGPoint, _ rhs: CGPoint) -> CGPoint {
        CGPoint(x: (lhs.x + rhs.x) / 2, y: (lhs.y + rhs.y) / 2)
    }

    // MARK: - PII 自动打码（P1）

    /// 自动识别图中的手机号/邮箱/身份证号，在这些位置加 blur 标注（脱敏）。
    /// 完全本地处理（OCR + 正则），不上传任何内容。
    /// - Returns: 打码的数量（0 表示未检测到 PII）
    @discardableResult
    func autoRedactPII() async -> Int {
        guard let image = sourceImage else { return 0 }
        let observations = (try? await OCRService.shared.recognizeWithPositions(in: image)) ?? []
        let piiMatches = PIIRedactor.detect(in: observations)
        guard !piiMatches.isEmpty else { return 0 }

        // 把 PII 匹配转成 blur 标注。Vision boundingBox 原点左下（Y 轴朝上），
        // AnnotationItem 的 rect 归一化但画布 Y 轴朝下，需 Y 翻转：y' = 1 - y - height。
        var added = 0
        for match in piiMatches {
            let bb = match.boundingBox
            let item = AnnotationItem(
                tool: .blur,
                rect: CGRect(x: bb.minX, y: 1 - bb.maxY, width: bb.width, height: bb.height),
                points: [],
                swatch: selectedSwatch,
                strokeWidth: strokeWidth,
                redactionDensity: AnnotationRedactionStrength.defaultDensity(for: .blur)
            )
            items.append(item)
            added += 1
        }
        if added > 0 {
            toastMessage = "已自动打码 \(added) 处敏感信息"
        }
        return added
    }

    /// 自动检测人脸并在人脸位置加 blur 标注（脱敏）。
    /// - Returns: 打码的人脸数量
    @discardableResult
    func autoRedactFaces() async -> Int {
        guard let image = sourceImage else { return 0 }
        let faceBoxes = (try? await OCRService.shared.detectFaces(in: image)) ?? []
        guard !faceBoxes.isEmpty else {
            toastMessage = "未检测到人脸"
            return 0
        }
        // Vision 坐标原点在左下角，画布原点在左上角，这里统一翻转纵坐标。
        let redactions = faceBoxes.map { faceBox in
            AnnotationItem(
                tool: .blur,
                rect: CGRect(
                    x: faceBox.minX,
                    y: 1 - faceBox.maxY,
                    width: faceBox.width,
                    height: faceBox.height
                ),
                points: [],
                swatch: selectedSwatch,
                strokeWidth: strokeWidth,
                redactionDensity: AnnotationRedactionStrength.defaultDensity(for: .blur)
            )
        }
        items.append(contentsOf: redactions)
        toastMessage = "已打码 \(faceBoxes.count) 张人脸"
        return faceBoxes.count
    }
}
