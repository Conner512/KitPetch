// Run after the native SwiftPM release tests with the matching toolchain.
// Only synthetic pixels in a disposable cache, no desktop or pasteboard access.
import AppKit
import Darwin
@testable import KitPetch

private struct Sample {
    let image: CGImage
    let features: ComparisonFeatures
    let png: Data
    let thumb: Data

    init(_ image: CGImage) {
        self.image = image
        features = .extract(image)
        png = StillFormat.pngData(image, dpi: nil)!
        thumb = ComparisonPixels.thumbnail(image)!
    }

    static func make(width: Int, height: Int, seed: Int) -> CGImage {
        let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        var state = UInt64(seed)
        func random(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(bound))
        }
        func rect(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ shade: Int) {
            canvas.setFillColor(gray: CGFloat(shade) / 255, alpha: 1)
            canvas.fill(CGRect(x: x, y: y, width: w, height: h))
        }
        if seed == 1 {
            for y in stride(from: 0, to: height, by: 40) {
                rect(0, y, width, 1, 214)
                for x in stride(from: 0, to: width, by: 232) {
                    rect(x + 10, y + 8, 22, 22, 80 + random(150))
                    for j in 0..<(4 + random(16)) {
                        rect(x + 39 + j * 9, y + 11, 2 + random(6), 6 + random(13), random(140))
                    }
                }
            }
        } else {
            for _ in 0..<60 {
                rect(random(width), random(height), 4 + random(60), 4 + random(50), random(190))
            }
        }
        return canvas.makeImage()!
    }
}

@main
struct ComparisonBenchmark {
    static var now: Double { ProcessInfo.processInfo.systemUptime }
    static func milliseconds(_ start: Double) -> Double { (now - start) * 1_000 }

    @MainActor static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KitPetchBench-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var prefs = Preferences()
        prefs.comparison.enabled = true
        prefs.comparison.customLimitMB = 1024
        let full = Sample(Sample.make(width: 2560, height: 1600, seed: 1))
        let crop = full.image.cropping(to: CGRect(x: 243, y: 549, width: 640, height: 400))!
        let others = (2...65).map { Sample(Sample.make(width: 256, height: 160, seed: $0)) }
        let date = Date()
        let store = ComparisonStore(directory: folder)
        var targets = Set<UUID>()
        print("Synthetic history. Six full table images inserted first, then 64 repeating abstract images.")
        print("New service per scale, warm disk. Time to 6 decoded thumbnails, excludes AppKit drawing.")
        for count in [100, 1000, 10000] {
            for index in store.records.count..<count {
                let sample = index < 6 ? full : others[index % others.count]
                let id = UUID()
                if index < 6 { targets.insert(id) }
                let entry = ComparisonRecord(id: id, date: date.addingTimeInterval(Double(index - 10000)),
                    source: nil, width: sample.image.width, height: sample.image.height, scale: 2, expiresAt: nil)
                try store.save(entry, png: sample.png, thumbnail: sample.thumb, limit: .max)
                try store.saveFeatures(sample.features.encoded, for: id, limit: .max)
            }
            let service = ComparisonService(directory: folder)
            let start = now
            service.configure(prefs)
            var warm: [Double] = []
            var total: [Double] = []
            var reviewed = 0
            var cold = 0.0
            let cpu = clock()
            for round in 0...20 {
                let begin = round == 0 ? start : now
                let session = ComparisonSession(current: crop, date: date)
                session.start(service, id: UUID())
                while session.searching && session.candidates.count < 6 {
                    precondition(now - begin < 60, "timeout")
                    try await Task.sleep(for: .milliseconds(1))
                }
                let page = session.candidates.prefix(6).map(\.id)
                precondition(Set(page) == targets)
                for id in page {
                    let thumb = await session.thumbnail(id)!
                    precondition(ComparisonGray(thumb, width: thumb.width, height: thumb.height) != nil)
                }
                let measured = milliseconds(begin)
                if round == 0 { cold = measured } else { warm.append(measured) }
                while service.busy || session.searching { try await Task.sleep(for: .milliseconds(1)) }
                if round > 0 { total.append(milliseconds(begin)) }
                reviewed = session.candidates.count
                session.close()
            }
            let reads = await service.repository.originalReads
            let rebuilds = await service.repository.rebuildReads
            precondition(reads == 0 && rebuilds == 0 && service.records.count == count)
            warm.sort()
            total.sort()
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print("N", count, "bytes", service.bytes, "fresh service ms", cold, "warm p50/p95 ms", warm[9], warm[18],
                  "full p50/p95 ms", total[9], total[18], "candidates", reviewed,
                  "query/rebuild original reads", reads, rebuilds, "CPU seconds", Double(clock()-cpu)/Double(CLOCKS_PER_SEC),
                  "process peak MiB", Double(usage.ru_maxrss) / 1_048_576)
            fflush(stdout)
        }
    }
}
