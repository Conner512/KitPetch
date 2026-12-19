import AppKit
import UniformTypeIdentifiers

/// Immutable snapshot of both original documents in display order. The same
/// full-size PNG is used for export and paste regardless of the current view.
struct ComparisonOutput {
    let left: EditorDocument
    let right: EditorDocument

    func flattened() -> CGImage? {
        guard let a = left.original, let b = right.original else { return nil }
        let width = a.width + b.width, height = max(a.height, b.height)
        guard width > 0, height > 0, width <= 100_000, height <= 100_000, width * height <= 100_000_000 else {
            return nil
        }
        let profile = a.colorSpace?.name == CGColorSpace.displayP3 || b.colorSpace?.name == CGColorSpace.displayP3
            ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        guard let space = CGColorSpace(name: profile),
              let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        cg.clear(CGRect(x: 0, y: 0, width: width, height: height))
        cg.interpolationQuality = .none
        for (x, doc) in [(0, left), (a.width, right)] {
            guard !Task.isCancelled else { return nil }
            cg.saveGState()
            cg.translateBy(x: CGFloat(x), y: CGFloat(height) - doc.state.crop.height)
            cg.clip(to: doc.state.crop)
            doc.draw(in: cg, state: doc.state)
            cg.restoreGState()
        }
        return cg.makeImage()
    }

    func png() async -> Data? {
        autoreleasepool {
            guard !Task.isCancelled, let image = flattened(), !Task.isCancelled else { return nil }
            return StillFormat.pngData(image, dpi: nil)
        }
    }

    static func write(_ data: Data, to url: URL) async throws {
        try Task.checkCancellation()
        try StillExport(format: .png, maximumBytes: .max).writeCopy(data, to: url)
    }
}

extension ComparisonSession {
    func exportPair(_ pair: ComparisonWorkspace) {
        guard let window = hostWindow, workspace === pair, outputTask == nil else { return }
        guard !pair.drawing else { outputFeedback?("请先完成当前标注。", true); return }
        pair.commitText()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.title = "导出对照图"
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        panel.nameFieldStringValue = "KitPetch 对照 " + format.string(from: Date()) + ".png"
        panel.message = "按原始尺寸保存完整画面，左侧为「\(pair.title(pair.order.left))」，右侧为「\(pair.title(pair.order.right))」。"
        panel.beginSheetModal(for: window) { [weak self, weak pair] response in
            guard response == .OK, let pair, let url = panel.url else { return }
            self?.renderPair(pair, savingTo: url)
        }
    }

    func renderPair(_ pair: ComparisonWorkspace, savingTo url: URL? = nil) {
        guard workspace === pair, outputTask == nil else { return }
        validateSelection()
        guard workspace === pair, !loadingDrop else { return }
        guard let snapshot = pair.snapshot() else { outputFeedback?("请先完成当前标注。", true); return }
        let generation = url == nil ? copyTarget?.changeCount : nil
        outputActivity?(true)
        outputTask = Task(priority: .userInitiated) {
            defer {
                outputTask = nil
                outputActivity?(false)
            }
            let png = await snapshot.png()
            guard !Task.isCancelled else { return }
            validateSelection()
            guard workspace === pair, !loadingDrop else { return }
            guard let png else { outputFeedback?("对照图合成失败，原图和标注已保留。", true); return }
            // A mask may have been added, removed or moved during encoding.
            // Do not publish an obsolete snapshot or overwrite a newer copy.
            guard pair.matches(snapshot) else { outputFeedback?("标注已变化，请重试。", true); return }
            if let url {
                do {
                    try await ComparisonOutput.write(png, to: url)
                    outputFeedback?("已保存对照图", false)
                } catch StillExportError.wouldOverwrite {
                    outputFeedback?("已有同名文件，请更换名称。", true)
                } catch is CancellationError {
                    return
                } catch {
                    outputFeedback?("无法保存对照图，请检查保存位置。", true)
                }
            } else if let generation, let copyTarget {
                guard copyTarget.changeCount == generation else {
                    outputFeedback?("剪贴板已变化，请重新复制。", true)
                    return
                }
                if copyTarget.write(.image(png), ifUnchangedSince: generation) {
                    outputFeedback?("已复制对照图", false)
                }
            }
        }
    }
}
