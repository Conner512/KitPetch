// Run from the KitPetch source directory, separate from the app and its data.
// mkdir -p .build/qa-load
// xcrun swiftc -O -parse-as-library -module-cache-path .build/qa-load/cache Sources/KitPetch/FileReferences.swift Sources/KitPetch/HistoryStore.swift Scripts/Benchmark/Endurance/main.swift -o .build/qa-load/endurance
// .build/qa-load/endurance | tee .build/qa-load/endurance.log
import AppKit
import Darwin

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func clockSeconds() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
}

private func usage() throws -> (rss: UInt64, peak: Int, cpu: Double) {
    var info = mach_task_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let n = Int(count)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: n) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    var process = rusage()
    guard status == KERN_SUCCESS, getrusage(RUSAGE_SELF, &process) == 0 else {
        throw Failure("Process counters unavailable")
    }
    let cpu = Double(process.ru_utime.tv_sec + process.ru_stime.tv_sec)
            + Double(process.ru_utime.tv_usec + process.ru_stime.tv_usec) / 1_000_000
    return (info.resident_size, process.ru_maxrss, cpu)
}

private func image(index: UInt32) throws -> Data {
    // A seeded noise patch plus flat pixels yield a large, reproducible PNG.
    let width = 3840, height = 2160
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let pixels = context.data?.assumingMemoryBound(to: UInt32.self) else { throw Failure("Bitmap") }
    var seed = index + 19
    for i in 0 ..< (width * 1_000) {
        seed ^= seed << 13
        seed ^= seed >> 17
        seed ^= seed << 5
        pixels[i] = seed | 0xff00_0000
    }
    guard let cg = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
        throw Failure("PNG encoding")
    }
    return png
}

@main @MainActor
private struct Endurance {
    static var timings: [String: [Double]] = [:]
    static var errors = 0

    static func time<T>(_ name: String, _ operation: () -> T) -> T {
        let start = clockSeconds()
        let value = operation()
        timings[name, default: []].append((clockSeconds() - start) * 1_000)
        return value
    }

    static func run() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent("KitPetch-load-" + UUID().uuidString)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: directory) }
        func open() -> HistoryStore {
            let db = HistoryStore(directory: directory, days: 30)
            db.onError = { _ in errors += 1 }
            return db
        }
        var store = open()
        let rounds = 36, period = 5.0, perRound = 15, maxImages = 12
        let start = clockSeconds()
        var filesizes = [Int]()
        var images = [UUID]()
        var maxDatabaseSize = 0
        func sample(_ phase: String) throws {
            let u = try usage()
            let file = directory.appendingPathComponent("history.sqlite")
            guard let bytes = try fileManager.attributesOfItem(atPath: file.path)[.size] as? Int else {
                throw Failure("Cannot stat temporary SQLite database")
            }
            maxDatabaseSize = max(maxDatabaseSize, bytes)
            print(String(format: "%@,%.3f,%d,%llu,%ld,%ld,%.6f,%d",
                         phase, clockSeconds() - start, store.records.count, u.rss, u.peak, bytes, u.cpu, errors))
            fflush(stdout)
        }
        print("phase,elapsed_s,records,rss_bytes,peak_rss_bytes,sqlite_bytes,process_cpu_s,storage_errors")
        try sample("start")
        for round in 1...rounds {
            let id: UUID = try autoreleasepool {
                for i in 0..<perRound {
                    let item = "测试 \(round)/\(i) " + String(repeating: "PDU ", count: 220)
                    guard let key = time("text_write", { store.add(.text(item), source: "QA") }),
                          time("text_read", { store.content(key) }) == .text(item) else { throw Failure("Text round trip") }
                    if i == 0 {
                        guard time("text_dedup", { store.add(.text(item), source: "QA") }) == key else {
                            throw Failure("Duplicate key")
                        }
                    }
                }
                let data = try image(index: UInt32(round))
                filesizes.append(data.count)
                guard let key = time("png_write", { store.add(.image(data), source: "QA") }),
                      time("png_read", { store.content(key) }) == .image(data) else { throw Failure("PNG round trip") }
                return key
            }
            images.append(id)
            let before = clockSeconds()
            guard await store.loadThumbnail(id) != nil else { throw Failure("Thumbnail") }
            timings["async_thumbnail", default: []].append((clockSeconds() - before) * 1_000)
            if images.count > maxImages {
                let old = images.removeFirst()
                time("delete_png") { store.delete(old) }
                guard !store.accessible(old) else { throw Failure("Deleted image still accessible") }
            }
            let matches = time("search") { store.records.filter { store.matches($0.id, query: "pdu") }.count }
            guard matches == round * perRound, store.records.count == matches + images.count,
                  errors == 0 else { throw Failure("Unexpected row count or storage error") }
            try sample("round_\(round)")
            // No catch-up bursts if the host was sleeping or under heavy load.
            let delay = max(1, start + Double(round) * period - clockSeconds())
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        try sample("loaded")
        let idleStart = clockSeconds()
        let cpuStart = try usage().cpu
        try await Task.sleep(nanoseconds: 30_000_000_000)
        let cpu = try usage().cpu - cpuStart
        let idle = clockSeconds() - idleStart
        try sample("idle_end")
        let snapshot = store.records
        store = time("reopen") { open() }
        guard snapshot == store.records, let newest = images.last,
              await store.loadThumbnail(newest) != nil else { throw Failure("Persistence") }
        try sample("reopened")
        guard time("clear", { store.clear() }), store.records.isEmpty, errors == 0 else {
            throw Failure("Failed to clear")
        }
        store = open()
        guard store.records.isEmpty, errors == 0 else { throw Failure("Reopened nonempty database") }
        try sample("cleared")
        print(String(format: "idle_wall_s=%.3f idle_cpu_s=%.6f single_core_percent=%.6f",
                     idle, cpu, cpu / idle * 100))
        print("png_min=\(filesizes.min()!) png_max=\(filesizes.max()!) max_sampled_sqlite=\(maxDatabaseSize)")
        for key in timings.keys.sorted() {
            let ms = timings[key]!.sorted()
            let median = (ms[(ms.count - 1) / 2] + ms[ms.count / 2]) / 2
            let p95 = ms[Int(ceil(Double(ms.count) * 0.95)) - 1]
            print(String(format: "%@ n=%d median_ms=%.4f p95_ms=%.4f max_ms=%.4f",
                         key, ms.count, median, p95, ms.last!))
        }
        try fileManager.removeItem(at: directory)
        print("PASS checks=content,dedup,thumbnail,search,eviction,reopen,clear,cleanup")
    }

    static func main() async {
        do { try await run() }
        catch { print("FAIL", error); exit(1) }
    }
}
