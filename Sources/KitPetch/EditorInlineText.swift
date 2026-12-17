import AppKit

extension EditorMark {
    // Keep both the label and its optional border inside the crop when
    // committing text or changing the font size, border or badge diameter.
    @MainActor mutating func fitLabel(in crop: CGRect) {
        if case .text = kind { wrapTextIfNeeded(in: crop) }
        let box = bounds
        move(by: CGPoint(x: max(crop.minX - box.minX, min(0, crop.maxX - box.maxX)),
                         y: min(crop.maxY - box.maxY, max(0, crop.minY - box.minY))))
    }

    func availableTextWidth(in crop: CGRect) -> CGFloat {
        max(1, crop.width - 2 * (borderStyle?.padding.width ?? 0))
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
        manager.ensureLayout(for: container)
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
            box.update(mark: mark, crop: stage.document.state.crop, image: contentFrame)
            addSubview(box)
            window?.makeFirstResponder(box.input)
            box.input.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            box.scrollToVisible(box.bounds)
        }
    }

    private func removeInlineText() {
        guard let box = inlineText else { return }
        inlineText = nil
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
        input.setAccessibilityHelp("回车换行，按 Command 和回车完成，按 Esc 取消。")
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
        let available = mark.availableTextWidth(in: crop)
        if container.size.width != available {
            container.size = CGSize(width: available, height: CGFloat.greatestFiniteMagnitude)
        }
        manager.ensureLayout(for: container)
        // usedRect(for:) may count the empty area after a line break as
        // occupied. Measuring each line prevents a jump to full width.
        var extent = CGSize(width: 0, height: lineHeight)
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
            extent.width = max(extent.width, used.maxX)
            extent.height = max(extent.height, used.maxY)
        }
        let sx = image.width / crop.width, sy = image.height / crop.height
        let width = min(available, extent.width)
        let height = max(extent.height, manager.extraLineFragmentUsedRect.maxY)
        border = input.string.isEmpty ? nil : mark.borderStyle
        let inset = mark.borderStyle?.padding ?? .zero
        // Leave the caret at the click. Slide the label inwards only when
        // it would cross the crop, as the document does when committing.
        let x = max(inset.width, min(crop.width - width - inset.width, mark.a.x - crop.minX))
        let y = max(inset.height, min(crop.height - height - inset.height, crop.maxY - mark.a.y))
        let boxWidth = border == nil ? min(crop.width, max(86 / sx, width + 5 / sx)) : width
        let left = min(x, crop.width - boxWidth)
        let padX = max(6 / sx, inset.width), padY = max(5 / sy, inset.height)
        let size = CGSize(width: boxWidth + 2 * padX, height: height + 2 * padY)
        frame = CGRect(x: image.minX + (left - padX) * sx, y: image.maxY - (y + height + padY) * sy,
                       width: size.width * sx, height: size.height * sy)
        bounds = CGRect(origin: .zero, size: size)
        labelRect = CGRect(x: x - left + padX, y: padY, width: width, height: height)
        input.frame = CGRect(x: x - left + padX, y: padY, width: max(1, boxWidth - (x - left)) + 2 / sx,
                             height: height + 1 / sy)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ink, frame.width > 0 else { return }
        // The permanent border is also the editing outline while typing.
        if let border, let ctx = NSGraphicsContext.current?.cgContext {
            border.draw(around: labelRect, ink: ink, in: ctx)
            return
        }
        let unit = bounds.width / frame.width
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5 * unit, dy: 1.5 * unit),
                                xRadius: 5 * unit, yRadius: 5 * unit)
        let contrast = ink == .white ? NSColor.black : .white
        contrast.withAlphaComponent(ink == .white ? 0.32 : 0.12).setFill()
        path.fill()
        contrast.withAlphaComponent(0.8).setStroke()
        path.lineWidth = 3 * unit
        path.stroke()
        ink.color.setStroke()
        path.lineWidth = 1.5 * unit
        path.stroke()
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
