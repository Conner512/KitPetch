import Foundation
import Vision

/// Receives upright image pixels only. The caller owns clipboard and retention policy.
enum TextRecognizer {
    struct Fragment {
        let text: String
        let bounds: CGRect  // Pixel coordinates, origin at the top left.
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
            return Fragment(text: text, bounds: rect)
        }
    }

    private static let worker = Worker()

    nonisolated static func recognize(_ image: CGImage) async throws -> String {
        var fragments = [Fragment]()
        for band in Band.slices(width: image.width, height: image.height) {
            try Task.checkCancellation()
            fragments += try await worker.read(image, band: band)
        }
        try Task.checkCancellation()
        return orderedText(fragments)
    }

    /// Serialize expensive Vision calls off the main actor. Yield between bands
    /// so a foreground selection needn't wait for a whole scrolling screenshot.
    private actor Worker {
        func read(_ image: CGImage, band: Band) async throws -> [Fragment] {
            try Task.checkCancellation()
            let job = Job()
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

        init() {
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US", "zh-Hant"]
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
                guard let candidate = item.topCandidates(1).first else { return nil }
                return band.fragment(candidate.string, normalized: item.boundingBox)
            }
        }
    }

    /// A horizontal line can contain several observations with slightly
    /// different baselines. Sort in two passes, never rewrite recognized glyphs.
    static func orderedText(_ input: [Fragment]) -> String {
        let fragments = input.sorted { $0.bounds.midY < $1.bounds.midY }
        var result = [String]()
        var row = [Fragment]()
        for fragment in fragments {
            if let anchor = row.first?.bounds,
               fragment.bounds.midY - anchor.midY > 0.45 * max(fragment.bounds.height, anchor.height) {
                result.append(line(row))
                row.removeAll(keepingCapacity: true)
            }
            row.append(fragment)
        }
        if !row.isEmpty { result.append(line(row)) }
        return result.joined(separator: "\n")
    }

    private static func line(_ parts: [Fragment]) -> String {
        var text = ""
        var previous: CGRect?
        for part in parts.sorted(by: { $0.bounds.minX < $1.bounds.minX }) {
            if let previous {
                let gap = part.bounds.minX - previous.maxX
                if gap > 0.18 * max(previous.height, part.bounds.height) { text += " " }
            }
            text += part.text
            previous = part.bounds
        }
        return text
    }
}
