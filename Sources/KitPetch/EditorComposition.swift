import AppKit

enum PhotoPlacement: String, CaseIterable {
    case overlay = "叠放在图上", right = "向右拼接", below = "向下拼接"

    var symbol: String {
        switch self {
        case .overlay: "square.on.square"
        case .right: "rectangle.split.2x1"
        case .below: "rectangle.split.1x2"
        }
    }
}

enum EditorInsertionError: LocalizedError {
    case tooMany, tooLarge, clipboard

    var errorDescription: String? {
        switch self {
        case .tooMany: "一次最多添加 12 张图片。请分批选择。"
        case .tooLarge: "图片或拼接后的画布过大。请减少图片数量、缩小图片或改用叠放。"
        case .clipboard: "剪贴板没有可用的图片。请先复制图片或本地图片文件。"
        }
    }
}

enum EditorImageInput: Sendable {
    case files([URL]), data(Data)

    func decode() throws -> [EditorPhoto] {
        switch self {
        case .data(let bytes): return [try EditorPhoto.read(bytes)]
        case .files(let files):
            guard (1...12).contains(files.count) else { throw EditorInsertionError.tooMany }
            var count = 0
            return try files.map { file in
                try Task.checkCancellation()
                let photo = try autoreleasepool { try EditorPhoto.read(file) }
                count += photo.pixelCount
                guard count <= EditorDocument.photoPixelLimit else { throw EditorInsertionError.tooLarge }
                return photo
            }
        }
    }
}

extension EditorDocument {
    static let photoPixelLimit = 80_000_000

    /// Plan the whole batch before changing the document. The original and
    /// inserted bitmaps keep their native resolution for later resizes.
    @discardableResult
    mutating func insert(_ photos: [EditorPhoto], placement: PhotoPlacement) throws -> UUID {
        guard (1...12).contains(photos.count) else { throw EditorInsertionError.tooMany }
        let total = (state.photos.compactMap(\.photo) + photos).reduce(0) { $0 + $1.pixelCount }
        guard total <= Self.photoPixelLimit else { throw EditorInsertionError.tooLarge }
        var next = state
        if placement != .overlay {
            let crop = state.crop
            next.originalClip = (state.originalClip ?? crop).intersection(crop)
            // A crop can cut through earlier photos or text. Their discarded
            // pixels must not return when the canvas grows in that direction.
            next.marks = state.marks.compactMap { mark in
                if mark.magnifier != nil { return mark }
                var copy = mark
                let area = mark.masksMargin ? canvas : crop
                let limit = (mark.clip ?? area).intersection(area)
                if mark.kind == .highlight {
                    // A highlight is just a rectangle, with no hidden bitmap.
                    // Trim its handles to the visible part so a later resize
                    // can extend onto the newly added image.
                    let visible = limit.intersection(mark.bounds)
                    guard !visible.isEmpty else { return nil }
                    copy.clip = nil
                    copy.setFrame(visible)
                    return copy
                }
                let margin = mark.photo != nil ? 0 : 5 * mark.weight
                let bounds = mark.bounds.insetBy(dx: -margin, dy: -margin)
                guard limit.intersects(bounds) else { return nil }
                if !limit.contains(bounds) { copy.clip = limit }
                return copy
            }
        }
        let previousCount = next.photos.count
        for (index, photo) in photos.enumerated() {
            let crop = next.crop
            let w = CGFloat(photo.pixels.width), h = CGFloat(photo.pixels.height)
            let rect: CGRect
            switch placement {
            case .overlay:
                rect = photo.fitted(in: crop, index: previousCount + index)
            case .right:
                rect = CGRect(x: crop.maxX, y: crop.maxY - h, width: w, height: h)
            case .below:
                rect = CGRect(x: crop.minX, y: crop.minY - h, width: w, height: h)
            }
            if placement != .overlay {
                next.crop = crop.union(rect).integral
                let size = next.crop.size
                guard max(size.width, size.height) <= 32_768, size.width * size.height <= 64_000_000,
                      next.background.layout(content: size, scale: scale).isValid else {
                    throw EditorInsertionError.tooLarge
                }
            }
            var layer = EditorMark(kind: .image(photo), a: .zero, b: .zero, ink: .black, weight: 1)
            layer.setFrame(rect)
            next.marks.append(layer)
        }
        guard let id = next.marks.last?.id else { throw EditorInsertionError.tooMany }
        commit { $0 = next }
        return id
    }

    mutating func reorderPhoto(_ id: UUID, front: Bool) {
        guard let index = state.marks.firstIndex(where: { $0.id == id && $0.photo != nil }) else { return }
        commit {
            let layer = $0.marks.remove(at: index)
            $0.marks.insert(layer, at: front ? $0.marks.endIndex : 0)
        }
    }
}
