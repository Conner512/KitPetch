import Foundation
import CoreImage
import Darwin
import Vision

/// Pixel coordinates relative to the upright, original screenshot, top left
/// origin. Equal strings can refer to different, independently tappable codes.
struct ShotQRCode: Identifiable, Equatable, Sendable {
    let id = UUID()
    let payload: String
    let bounds: CGRect
    private let corners: [CGPoint]

    init(payload: String, bounds: CGRect) {
        self.payload = payload
        self.bounds = bounds
        corners = []
    }

    /// Both system detectors report points relative to the lower left.
    init?(payload: String?, bottomLeftPoints: [CGPoint], in tile: CGRect, normalized: Bool) {
        guard let payload, !payload.isEmpty, bottomLeftPoints.count == 4 else { return nil }
        let points = bottomLeftPoints.map {
            CGPoint(x: tile.minX + $0.x * (normalized ? tile.width : 1),
                    y: tile.maxY - $0.y * (normalized ? tile.height : 1))
        }
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let enclosing = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        let clipped = tile.intersection(enclosing)
        guard clipped.width >= 1, clipped.height >= 1 else { return nil }
        self.payload = payload
        self.corners = points
        self.bounds = clipped
    }

    func contains(_ point: CGPoint) -> Bool {
        guard bounds.contains(point) else { return false }
        guard !corners.isEmpty else { return true }
        // Rotated codes may have overlapping bounding boxes. Only a point
        // within all four edges can activate the code.
        var positive = false, negative = false
        for i in corners.indices {
            let a = corners[i], b = corners[(i + 1) % corners.count]
            let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if cross > 0 { positive = true }
            if cross < 0 { negative = true }
        }
        return !(positive && negative)
    }

    /// Only explicit web links may have an Open action. Never guess schemes,
    /// invoke data detectors or run login, payment or Wi-Fi payloads.
    var webURL: URL? {
        guard payload.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !payload.contains("\\"), let separator = payload.range(of: "://"),
              ["http", "https"].contains(payload[..<separator.lowerBound].lowercased()) else { return nil }
        let authority = payload[separator.upperBound...].prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains("%"), !authority.hasSuffix(":"),
              let url = URL(string: payload), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, (1...65535).contains(url.port ?? 80) else { return nil }
        if host.contains(":") {
            var ip = in6_addr()
            guard authority.hasPrefix("["), inet_pton(AF_INET6, host, &ip) == 1 else { return nil }
        } else {
            let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !authority.hasPrefix("["), !domain.isEmpty, domain.count <= 253,
                  domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { return nil }
        }
        // URL.port can be nil for deliberately oversized decimal ports.
        guard url.port != nil || !authority.contains(":") || authority.hasSuffix("]") else { return nil }
        return url
    }

    var domain: String? {
        guard let url = webURL, let host = url.host else { return nil }
        let name = host.contains(":") ? "[\(host)]" : host
        return name + (url.port.map { ":\($0)" } ?? "")
    }
}

enum QRScanner {
    private static let worker = Worker()

    static func detect(_ image: CGImage) async -> [ShotQRCode] {
        guard !Task.isCancelled, image.width > 0, image.height > 0,
              image.width <= 64_000_000 / image.height else { return [] }
        return await scan {
            var codes = [ShotQRCode]()
            for tile in tiles(width: image.width, height: image.height) {
                guard !Task.isCancelled else { return [] }
                let result = await worker.read(image, in: tile)
                for code in result where !codes.contains(where: { duplicates($0, code) }) {
                    codes.append(code)
                }
            }
            return codes
        }
    }

    /// Overlapping tiles preserve small modules in long screenshots. Suppress
    /// only a duplicate detection at the same location, never equal hosts.
    static func tiles(width: Int, height: Int) -> [CGRect] {
        func ranges(_ length: Int) -> [Range<Int>] {
            if length <= 3584 { return [0..<length] }
            let count = (length + 2559) / 2560
            return (0..<count).map { index in
                max(0, length * index / count - 512)..<min(length, length * (index + 1) / count + 512)
            }
        }
        let columns = ranges(width)
        return ranges(height).flatMap { row in
            columns.map { CGRect(x: $0.lowerBound, y: row.lowerBound, width: $0.count, height: row.count) }
        }
    }

    static func duplicates(_ a: ShotQRCode, _ b: ShotQRCode) -> Bool {
        guard a.payload == b.payload else { return false }
        let area = a.bounds.intersection(b.bounds)
        return !area.isEmpty && area.width * area.height >
            0.7 * min(a.bounds.width * a.bounds.height, b.bounds.width * b.bounds.height)
    }

    // A slow system detector must not delay preview actions. The serial
    // worker bounds resource use; cancellation also reaches the live VNRequest.
    static func scan(timeout: Duration = .seconds(6),
                     operation: @escaping @Sendable () async -> [ShotQRCode]) async -> [ShotQRCode] {
        let results = AsyncStream<[ShotQRCode]> { continuation in
            let detection = Task(priority: .utility) {
                let codes = await operation()
                if !Task.isCancelled { continuation.yield(codes) }
                continuation.finish()
            }
            let timer = Task {
                try await Task.sleep(for: timeout)
                continuation.finish()
            }
            continuation.onTermination = { _ in detection.cancel(); timer.cancel() }
        }
        var iterator = results.makeAsyncIterator()
        let result = await iterator.next()
        return Task.isCancelled ? [] : result ?? []
    }

    private actor Worker {
        func read(_ image: CGImage, in tile: CGRect) async -> [ShotQRCode] {
            guard !Task.isCancelled, let pixels = image.cropping(to: tile) else { return [] }
            let job = Job()
            return await withTaskCancellationHandler {
                autoreleasepool {
                    guard !Task.isCancelled else { return [] }
                    do { return try job.read(pixels, in: tile) }
                    catch {
                        guard !Task.isCancelled else { return [] }
                        return fallback(pixels, in: tile)
                    }
                }
            } onCancel: { job.cancel() }
        }

        private func fallback(_ pixels: CGImage, in tile: CGRect) -> [ShotQRCode] {
            let detector = CIDetector(ofType: CIDetectorTypeQRCode,
                                      context: CIContext(options: [.useSoftwareRenderer: true]),
                                      options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
            return (detector?.features(in: CIImage(cgImage: pixels)) ?? []).compactMap { feature in
                guard let code = feature as? CIQRCodeFeature else { return nil }
                return ShotQRCode(payload: code.messageString,
                                  bottomLeftPoints: [code.topLeft, code.topRight, code.bottomRight, code.bottomLeft],
                                  in: tile, normalized: false)
            }
        }
    }

    /// Only cancellation is allowed concurrently with perform().
    private final class Job: @unchecked Sendable {
        private let request = VNDetectBarcodesRequest()

        init() {
            request.revision = VNDetectBarcodesRequestRevision4
            request.symbologies = [.qr, .microQR]
            request.preferBackgroundProcessing = true
        }

        func cancel() { request.cancel() }
        func read(_ image: CGImage, in tile: CGRect) throws -> [ShotQRCode] {
            try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
            return (request.results ?? []).compactMap { code in
                ShotQRCode(payload: code.payloadStringValue,
                           bottomLeftPoints: [code.topLeft, code.topRight, code.bottomRight, code.bottomLeft],
                           in: tile, normalized: true)
            }
        }
    }
}
