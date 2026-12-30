import CoreGraphics

enum EditorHighlightStyle: CaseIterable, Hashable {
    case spotlight, tint
}

extension EditorMark {
    var isHighlighter: Bool {
        if case .highlighter = kind { return true }
        return false
    }

    var isSpotlight: Bool { kind == .highlight && highlightStyle == .spotlight }
}

extension EditorDocument.State {
    /// The live drag and the committed edit must use the same spotlight
    /// intensity. One undo step restores all windows in the shared shade.
    mutating func put(_ mark: EditorMark) {
        if mark.isSpotlight {
            for index in marks.indices where marks[index].isSpotlight {
                marks[index].highlightOpacity = mark.highlightOpacity
            }
        }
        if let index = marks.firstIndex(where: { $0.id == mark.id }) {
            marks[index] = mark
        } else {
            marks.append(mark)
        }
    }

    /// Clip out each window separately. One even-odd path with all windows
    /// would incorrectly darken the intersection of overlapping highlights.
    func drawSpotlights(in context: CGContext) {
        var opacity: CGFloat?
        for mark in marks where mark.isSpotlight {
            let window = mark.bounds.intersection(crop).intersection(mark.clip ?? crop)
            guard !window.isEmpty else { continue }
            if opacity == nil {
                context.saveGState()
                opacity = mark.highlightOpacity
            }
            context.addRect(crop)
            context.addRect(window)
            context.clip(using: .evenOdd)
        }
        guard let opacity else { return }
        context.setBlendMode(.sourceAtop)
        context.setFillColor(gray: 0, alpha: opacity)
        context.fill(crop)
        context.restoreGState()
    }
}
