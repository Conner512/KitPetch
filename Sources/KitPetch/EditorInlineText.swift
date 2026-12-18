import AppKit

private extension NSLayoutManager {
    /// A user-set width may eventually be too narrow for the vertical space,
    /// especially after typing more lines. Find the nearest width that fits.
    func layoutText(_ container: NSTextContainer, width: CGFloat, limit: CGSize) {
        func layout(at width: CGFloat) {
            if container.size.width != width {
                container.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            }
            ensureLayout(for: container)
        }
        layout(at: width)
        guard width < limit.width, usedRect(for: container).height > limit.height else { return }
        var low = width, high = limit.width
        while high - low > 1 {
            let middle = (low + high) / 2
            layout(at: middle)
            if usedRect(for: container).height > limit.height { low = middle }
            else { high = middle }
        }
        layout(at: high)
    }
}

extension EditorMark {
    // Keep both the label and its optional border inside the crop when
    // committing text or changing the font size, border or badge diameter.
    @MainActor mutating func fitLabel(in crop: CGRect) {
        if case .text = kind {
            if var textBox {
                let padding = borderStyle?.padding ?? .zero
                textBox.width = availableTextWidth(in: crop)
                textBox.height = min(textBox.height, max(1, crop.height - 2 * padding.height))
                self.textBox = textBox
            }
            wrapTextIfNeeded(in: crop)
        }
        let box = bounds
        move(by: CGPoint(x: max(crop.minX - box.minX, min(0, crop.maxX - box.maxX)),
                         y: min(crop.maxY - box.maxY, max(0, crop.minY - box.minY))))
    }

    func availableTextWidth(in crop: CGRect) -> CGFloat {
        let maximum = crop.width - 2 * (borderStyle?.padding.width ?? 0)
        return max(1, min(textBox?.width ?? maximum, maximum))
    }

    /// Resize the content box around its opposite edge. Reflow from the
    /// source string every time, so drag reversals never accumulate breaks.
    @MainActor func resizedText(from box: CGRect, handle: Int, delta: CGPoint, in crop: CGRect) -> Self {
        guard case .text = kind, !crop.isEmpty, (0...7).contains(handle) else { return self }
        let left = handle == 0 || handle == 2 || handle == 4
        let right = handle == 1 || handle == 3 || handle == 5
        let bottom = handle == 0 || handle == 3 || handle == 6
        let top = handle == 1 || handle == 2 || handle == 7
        guard ((left || right) && delta.x != 0) || ((top || bottom) && delta.y != 0) else { return self }
        let inset = borderStyle?.padding ?? .zero
        let minWidth = min(box.width, weight + 2 * inset.width)
        let minHeight = min(box.height, weight + 2 * inset.height)
        let x0 = left ? max(crop.minX, min(box.maxX - minWidth, box.minX + delta.x)) : box.minX
        let x1 = right ? min(crop.maxX, max(box.minX + minWidth, box.maxX + delta.x)) : box.maxX
        let y0 = bottom ? max(crop.minY, min(box.maxY - minHeight, box.minY + delta.y)) : box.minY
        let y1 = top ? min(crop.maxY, max(box.minY + minHeight, box.maxY + delta.y)) : box.maxY
        var next = self
        let height = (bottom || top) && delta.y != 0 ? y1 - y0 - 2 * inset.height : textBox?.height ?? 1
        next.textBox = CGSize(width: max(1, x1 - x0 - 2 * inset.width), height: max(1, height))
        next.wrapTextIfNeeded(in: crop)
        let size = next.bounds.size
        // Keep the last visible line when shrinking. A box cannot be made
        // so narrow that reflow would hide part of the annotation.
        guard size.height <= max(crop.height, box.height) + 0.01 else { return self }
        let x = min(max(crop.minX, left ? box.maxX - size.width : x0), crop.maxX - size.width)
        let y = max(min(crop.maxY, top ? box.minY + size.height : y1), crop.minY + size.height)
        next.move(by: CGPoint(x: x + inset.width - a.x, y: y - inset.height - a.y))
        return next
    }

    /// Export uses draw(at:), which respects explicit newlines but has no
    /// wrapping width. Preserve the same breaks as the live TextKit layout.
    @MainActor mutating func wrapTextIfNeeded(in crop: CGRect) {
        wrappedText = nil
        let width = availableTextWidth(in: crop)
        guard let label, crop.width > 0, label.size().width > width else { return }
        let storage = NSTextStorage(attributedString: label)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let padding = borderStyle?.padding ?? .zero
        manager.layoutText(container, width: width, limit: crop.insetBy(dx: padding.width, dy: padding.height).size)
        textBox?.width = container.size.width
        let source = label.string as NSString
        var breaks: [Int] = []
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, _, _, range, _ in
            guard range.length > 0, range.location < manager.numberOfGlyphs else { return }
            let start = manager.characterIndexForGlyph(at: range.location)
            guard start > 0, start < source.length else { return }
            if source.rangeOfCharacter(from: .newlines, options: [],
                                        range: NSRange(location: start - 1, length: 1)).location == NSNotFound {
                breaks.append(start)
            }
        }
        let result = NSMutableString(string: label.string)
        for start in breaks.reversed() { result.insert("\n", at: start) }
        wrappedText = result as String
    }
}

extension EditorSurface {
    func syncInlineText() {
        guard let stage, let mark = stage.textDraft.wrappedValue, case .text(let text) = mark.kind else {
            removeInlineText()
            return
        }
        guard !contentFrame.isEmpty else { return }
        if let inlineText, inlineText.id == mark.id {
            inlineText.update(mark: mark, crop: stage.document.state.crop, image: contentFrame)
        } else {
            removeInlineText()
            let box = EditorInlineText(id: mark.id, text: text)
            inlineText = box
            addSubview(box)
            box.update(mark: mark, crop: stage.document.state.crop, image: contentFrame)
            window?.makeFirstResponder(box.input)
            box.input.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            box.scrollToVisible(box.bounds)
        }
    }

    private func removeInlineText() {
        guard let box = inlineText else { return }
        inlineText = nil
        resetDrag()
        if window?.firstResponder === box.input { window?.makeFirstResponder(self) }
        box.input.undoManager?.removeAllActions()
        box.removeFromSuperview()
        needsDisplay = true
    }

    func finishInlineText(_ commit: Bool) {
        guard let stage, stage.textDraft.wrappedValue != nil else { return }
        removeInlineText()
        stage.finishText(commit)
    }
}

/// The host scales its bounds, keeping the layout manager and fonts in
/// original image pixels even while the viewport is pinching.
final class EditorInlineText: NSView {
    let id: UUID
    let input = EditorTextView(frame: .zero)
    private var ink: EditorInk?
    private var weight: CGFloat?
    private var border: EditorTextBorder?
    private var labelRect = CGRect.zero
    private(set) var selection: EditorSelection?
    private(set) var sourceFrame = CGRect.zero
    override var isFlipped: Bool { true }

    init(id: UUID, text: String) {
        self.id = id
        super.init(frame: .zero)
        input.isRichText = false
        input.importsGraphics = false
        input.drawsBackground = false
        input.isHorizontallyResizable = false
        input.isVerticallyResizable = false
        input.textContainerInset = .zero
        input.textContainer?.widthTracksTextView = false
        input.textContainer?.heightTracksTextView = false
        input.textContainer?.lineFragmentPadding = 0
        input.isAutomaticSpellingCorrectionEnabled = false
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.string = text
        input.allowsUndo = true
        input.setAccessibilityLabel("图片上的文字")
        input.setAccessibilityHelp("拖动框边可调整文字区域。回车换行，按 Command 和回车完成，按 Esc 取消。")
        addSubview(input)
    }

    required init?(coder: NSCoder) { fatalError() }

    // The padding belongs to the text box, even when the caret sits at
    // the far right of the image and the input itself is only a few pixels.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(input)
    }

    func update(mark: EditorMark, crop: CGRect, image: CGRect) {
        guard !crop.isEmpty, !image.isEmpty, let container = input.textContainer,
              let manager = input.layoutManager else { return }
        let font = NSFont.systemFont(ofSize: mark.weight, weight: .semibold)
        let lineHeight = manager.defaultLineHeight(for: font)
        if !input.hasMarkedText(), weight != mark.weight || ink != mark.ink {
            weight = mark.weight
            ink = mark.ink
            // Fonts substituted for Chinese glyphs can have a shorter line
            // height. Match the semibold system font used by the export.
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = lineHeight
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: mark.ink.color, .paragraphStyle: paragraph
            ]
            if let storage = input.textStorage {
                storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            }
            input.typingAttributes = attributes
            input.insertionPointColor = mark.ink.color
        }
        let inset = mark.borderStyle?.padding ?? .zero
        manager.layoutText(container, width: mark.availableTextWidth(in: crop),
                           limit: crop.insetBy(dx: inset.width, dy: inset.height).size)
        let available = container.size.width
        // usedRect(for:) may count the empty area after a line break as
        // occupied. Measuring each line prevents a jump to full width.
        var extent = CGSize(width: 0, height: lineHeight)
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
            extent.width = max(extent.width, used.maxX)
            extent.height = max(extent.height, used.maxY)
        }
        let sx = image.width / crop.width, sy = image.height / crop.height
        let width = mark.textBox == nil ? min(available, extent.width) : available
        let requestedHeight = min(mark.textBox?.height ?? 0, max(1, crop.height - 2 * inset.height))
        let height = max(extent.height, manager.extraLineFragmentUsedRect.maxY, requestedHeight)
        border = input.string.isEmpty ? nil : mark.borderStyle
        // Leave the caret at the click. Slide the label inwards only when
        // it would cross the crop, as the document does when committing.
        let x = max(inset.width, min(crop.width - width - inset.width, mark.a.x - crop.minX))
        let y = max(inset.height, min(crop.height - height - inset.height, crop.maxY - mark.a.y))
        let padX = max(6 / sx, inset.width), padY = max(5 / sy, inset.height)
        let boxWidth = input.string.isEmpty && mark.textBox == nil ? min(available, 86 / sx) : width
        let left = min(x, crop.width - boxWidth - inset.width)
        let size = CGSize(width: boxWidth + 2 * padX, height: height + 2 * padY)
        frame = CGRect(x: image.minX + (left - padX) * sx, y: image.maxY - (y + height + padY) * sy,
                       width: size.width * sx, height: size.height * sy)
        bounds = CGRect(origin: .zero, size: size)
        labelRect = CGRect(x: padX, y: padY, width: boxWidth, height: height)
        input.frame = CGRect(x: x - left + padX, y: padY, width: max(1, boxWidth - (x - left)) + 2 / sx,
                             height: height + 1 / sy)
        sourceFrame = CGRect(x: crop.minX + left, y: crop.maxY - y - height,
                             width: boxWidth, height: height).insetBy(dx: -inset.width, dy: -inset.height)
        if let surface = superview as? EditorSurface {
            let outline = border?.box(around: labelRect) ?? labelRect
            selection = EditorSelection(textFrame: convert(outline, to: surface), bordered: border != nil,
                                        canvas: surface.bounds)
            surface.needsDisplay = true
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ink, let border, let ctx = NSGraphicsContext.current?.cgContext else { return }
        border.draw(around: labelRect, ink: ink, in: ctx)
    }
}

final class EditorTextView: NSTextView {
    private var surface: EditorSurface? { superview?.superview as? EditorSurface }
    private let typingUndo = UndoManager()
    override var undoManager: UndoManager? { typingUndo }

    override func didChangeText() {
        super.didChangeText()
        guard let surface, let stage = surface.stage, let box = surface.inlineText, box.input === self,
              var draft = stage.textDraft.wrappedValue, draft.id == box.id else { return }
        draft.kind = .text(string)
        stage.textDraft.wrappedValue = draft
        box.update(mark: draft, crop: stage.document.state.crop, image: surface.contentFrame)
    }

    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText() else { super.cancelOperation(sender); return }
        surface?.finishInlineText(false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.contains(.command),
           [36, 76].contains(event.keyCode), !hasMarkedText() {
            surface?.finishInlineText(true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
