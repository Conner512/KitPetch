import Foundation
import Vision

/// Receives upright image pixels only. The caller owns clipboard and retention policy.
enum TextRecognizer {
    struct Fragment {
        let text: String
        let bounds: CGRect  // Pixel coordinates, origin at the top left.
        var leadingSpace = false
        var trailingSpace = false
        var visibleColonGap = false
    }

    /// Long screenshots are processed at the source resolution. Include context
    /// across each seam but assign a line to just one band by its midpoint.
    struct Band {
        let rows: Range<Int>
        let crop: CGRect

        static func slices(width: Int, height: Int) -> [Band] {
            let count = height <= 3072 ? 1 : (height + 2047) / 2048
            return (0..<count).map { index in
                let rows = (height * index / count)..<(height * (index + 1) / count)
                let start = max(0, rows.lowerBound - 96)
                let end = min(height, rows.upperBound + 96)
                return Band(rows: rows, crop: CGRect(x: 0, y: start, width: width, height: end - start))
            }
        }

        func fragment(_ string: String, normalized box: CGRect) -> Fragment? {
            let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !box.isEmpty else { return nil }
            // Vision counts up from the bottom of the cropped image.
            let rect = CGRect(x: box.minX * crop.width, y: crop.minY + (1 - box.maxY) * crop.height,
                              width: box.width * crop.width, height: box.height * crop.height)
            guard rect.midY >= CGFloat(rows.lowerBound), rect.midY < CGFloat(rows.upperBound) else { return nil }
            return Fragment(text: text, bounds: rect, leadingSpace: string.first == " ",
                            trailingSpace: string.last == " ")
        }
    }

    private static let worker = Worker()

    /// Only foreground screen selections get the paper-margin pass. Long
    /// screenshots and the clipboard's background queue keep their original path.
    nonisolated static func recognizeSelection(_ image: CGImage) async throws -> String {
        try Task.checkCancellation()
        guard let page = await worker.prepare(image) else {
            return try await unmodified(image, preserveBoundarySpaces: true)
        }
        let band = Band(rows: 0..<page.height, crop: CGRect(x: 0, y: 0, width: page.width, height: page.height))
        let primary = try? await worker.read(page, band: band)
        try Task.checkCancellation()
        guard let primary, !primary.isEmpty else {
            return try await unmodified(image, preserveBoundarySpaces: true)
        }
        let resolved: [Fragment]
        if primary.contains(where: { punctuationAlternative(for: $0.text) != nil }) {
            // English-only Vision can corrupt Chinese and identifiers. Its
            // vote is limited to punctuation in an otherwise identical Latin line.
            let english = try? await worker.read(page, band: band, latin: true)
            try Task.checkCancellation()
            resolved = checkedPunctuation(primary, against: english ?? [])
        } else {
            resolved = primary
        }
        return orderedText(resolved, preserveBoundarySpaces: true)
    }

    private static func punctuationAlternative(for text: String) -> String? {
        // Multilingual Vision can join the next word to a colon even on
        // clean paper. Never infer a space from syntax alone, or change
        // standalone identifiers, addresses, times or paths.
        if let colon = text.firstIndex(of: ":"), text.contains(" "),
           text.lastIndex(of: ":") == colon,
           let before = text[..<colon].last, before.isLetter || before.isNumber,
           text[text.index(after: colon)...].first?.isLetter == true,
           text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || " :-.,!".contains($0)) }) {
            return text.replacingOccurrences(of: ":", with: ": ")
        }
        guard text.contains(where: { "！，？：；".contains($0) }),
              text.allSatisfy({ $0.isASCII || "！，？：；".contains($0) }),
              text.filter({ $0.isLetter }).count >= 3 else { return nil }
        return text.folding(options: .widthInsensitive, locale: nil)
    }

    static func checkedPunctuation(_ parts: [Fragment], against english: [Fragment]) -> [Fragment] {
        parts.map { part in
            guard let alternate = punctuationAlternative(for: part.text), english.contains(where: { other in
                guard other.text == alternate, !part.text.contains(":") || other.visibleColonGap else { return false }
                let intersection = part.bounds.intersection(other.bounds)
                let union = part.bounds.union(other.bounds)
                return !intersection.isNull && intersection.width * intersection.height >
                    0.6 * union.width * union.height
            }) else { return part }
            return Fragment(text: alternate, bounds: part.bounds,
                            leadingSpace: part.leadingSpace, trailingSpace: part.trailingSpace)
        }
    }

    nonisolated static func recognize(_ image: CGImage) async throws -> String {
        try await unmodified(image, preserveBoundarySpaces: false)
    }

    private static func unmodified(_ image: CGImage, preserveBoundarySpaces: Bool) async throws -> String {
        var fragments = [Fragment]()
        for band in Band.slices(width: image.width, height: image.height) {
            try Task.checkCancellation()
            fragments += try await worker.read(image, band: band)
        }
        try Task.checkCancellation()
        return orderedText(fragments, preserveBoundarySpaces: preserveBoundarySpaces)
    }

    /// Serialize expensive Vision calls off the main actor. Yield between bands
    /// so a foreground selection needn't wait for a whole scrolling screenshot.
    private actor Worker {
        func prepare(_ image: CGImage) -> CGImage? {
            guard !Task.isCancelled else { return nil }
            return autoreleasepool { ScreenTextPixels.prepared(image) }
        }

        func read(_ image: CGImage, band: Band, latin: Bool = false) async throws -> [Fragment] {
            try Task.checkCancellation()
            let job = Job(latin: latin)
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                do {
                    return try autoreleasepool { try job.read(image, band: band) }
                } catch {
                    try Task.checkCancellation()
                    throw error
                }
            } onCancel: {
                job.cancel()
            }
        }
    }

    /// Only VNRequest.cancel() may run concurrently with perform(). Configuration
    /// and result access are confined to the worker, with one request per band.
    private final class Job: @unchecked Sendable {
        private let request = VNRecognizeTextRequest()

        private let latin: Bool

        init(latin: Bool) {
            self.latin = latin
            request.recognitionLevel = .accurate
            request.recognitionLanguages = latin ? ["en-US"] : ["zh-Hans", "en-US", "zh-Hant"]
            // Dictionary corrections can turn host names, commands and IDs into words.
            request.usesLanguageCorrection = false
            request.preferBackgroundProcessing = Task.currentPriority < .userInitiated
        }

        func cancel() { request.cancel() }

        func read(_ image: CGImage, band: Band) throws -> [Fragment] {
            let pixels: CGImage
            if band.rows.count == image.height { pixels = image }
            else if let tile = image.cropping(to: band.crop) { pixels = tile }
            else { throw CocoaError(.fileReadCorruptFile) }
            try VNImageRequestHandler(cgImage: pixels, orientation: .up).perform([request])
            return (request.results ?? []).compactMap { item in
                guard let candidate = item.topCandidates(1).first,
                      var part = band.fragment(candidate.string, normalized: item.boundingBox) else { return nil }
                if latin, let range = candidate.string.range(of: ": "),
                   range.upperBound < candidate.string.endIndex,
                   let left = try? candidate.boundingBox(for: range.lowerBound..<candidate.string.index(after: range.lowerBound)),
                   let right = try? candidate.boundingBox(for: range.upperBound..<candidate.string.index(after: range.upperBound)),
                   left.boundingBox.maxX < right.boundingBox.minX {
                    let x = (left.boundingBox.maxX + right.boundingBox.minX) * 0.5 * CGFloat(pixels.width)
                    part.visibleColonGap = ScreenTextPixels.hasWordGap(pixels, at: x, line: part.bounds)
                }
                return part
            }
        }
    }

    /// A horizontal line can contain several observations with slightly
    /// different baselines. Sort in two passes, never rewrite recognized glyphs.
    static func orderedText(_ input: [Fragment], preserveBoundarySpaces: Bool = false) -> String {
        let fragments = input.sorted { $0.bounds.midY < $1.bounds.midY }
        var result = [String]()
        var row = [Fragment]()
        for fragment in fragments {
            if let anchor = row.first?.bounds,
               fragment.bounds.midY - anchor.midY > 0.45 * max(fragment.bounds.height, anchor.height) {
                result.append(line(row, preserveBoundarySpaces: preserveBoundarySpaces))
                row.removeAll(keepingCapacity: true)
            }
            row.append(fragment)
        }
        if !row.isEmpty { result.append(line(row, preserveBoundarySpaces: preserveBoundarySpaces)) }
        return result.joined(separator: "\n")
    }

    private static func line(_ parts: [Fragment], preserveBoundarySpaces: Bool) -> String {
        var text = ""
        var previous: Fragment?
        for part in parts.sorted(by: { $0.bounds.minX < $1.bounds.minX }) {
            if let previous {
                let gap = part.bounds.minX - previous.bounds.maxX
                let explicit = preserveBoundarySpaces && (previous.trailingSpace || part.leadingSpace)
                    && mixedNumberBoundary(previous.text.last, part.text.first)
                if explicit || gap > 0.18 * max(previous.bounds.height, part.bounds.height) { text += " " }
            }
            text += part.text
            previous = part
        }
        return text
    }

    private static func mixedNumberBoundary(_ lhs: Character?, _ rhs: Character?) -> Bool {
        guard let lhs, let rhs else { return false }
        func han(_ c: Character) -> Bool {
            guard let u = c.unicodeScalars.first else { return false }
            return (0x3400...0x4DBF).contains(u.value) || (0x4E00...0x9FFF).contains(u.value)
        }
        return (han(lhs) && rhs.isNumber) || (lhs.isNumber && han(rhs))
    }
}
