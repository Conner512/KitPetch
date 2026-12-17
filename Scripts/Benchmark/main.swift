import AppKit
import Foundation

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("KitPetch-bench-" + UUID().uuidString)
defer { try? FileManager.default.removeItem(at: directory) }
let store = HistoryStore(directory: directory, days: 30)
store.onError = { _ in fatalError("storage error") }
var textMs = [Double]()
var imageMs = [Double]()
var thumbnailMs = [Double]()
var sizes = [Int]()
func elapsed(_ start: CFAbsoluteTime) -> Double { (CFAbsoluteTimeGetCurrent()-start)*1000 }
func sample(_ times:[Double]) -> String {
   let sorted = times.sorted()
   return String(format:"n=%d min=%.3f median=%.3f max=%.3f ms", times.count, sorted.first!, sorted[times.count/2], sorted.last!)
}
let db = directory.appendingPathComponent("history.sqlite")
func sizeOnDisk() -> Int { (try? FileManager.default.attributesOfItem(atPath: db.path)[.size] as? Int) ?? 0 }
var seed: UInt32 = 19
for n in 0..<8 {
    autoreleasepool {
        for i in 0..<25 {
            let input = "实验样本 \(n)/\(i) " + String(repeating: "PDU ", count: 220)
            let t = CFAbsoluteTimeGetCurrent()
            guard store.add(.text(input), source:"Test") != nil else { fatalError() }
            textMs.append(elapsed(t))
        }
        let cg = CGContext(data: nil, width: 3840, height: 2160, bitsPerComponent: 8,
                           bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let pixels = cg.data!.assumingMemoryBound(to: UInt32.self)
        for i in 0..<(3840 * 2160) {
            seed ^= seed << 13
            seed ^= seed >> 17
            seed ^= seed << 5
            pixels[i] = seed | 0xFF000000
        }
        let rep = NSBitmapImageRep(cgImage: cg.makeImage()!)
        let image = rep.representation(using:.png, properties:[:])!
        sizes.append(image.count)
        var t = CFAbsoluteTimeGetCurrent()
        guard let id = store.add(.image(image),source:"Test") else { fatalError() }
        imageMs.append(elapsed(t))
        t = CFAbsoluteTimeGetCurrent()
        precondition(store.thumbnail(id) != nil)
        thumbnailMs.append(elapsed(t))
    }
}
print("text write", sample(textMs))
print("image write", sample(imageMs), "PNG byte range", sizes.min()!, sizes.max()!)
print("thumbnail", sample(thumbnailMs))
var t = CFAbsoluteTimeGetCurrent()
let found = store.records.filter { store.matches($0.id,query:"pdu") }
print("search in",store.records.count,"matched",found.count,"ms",elapsed(t),"disk",sizeOnDisk())
t = CFAbsoluteTimeGetCurrent()
store.clear()
print("clear ms",elapsed(t),"disk",sizeOnDisk())
memory()
func memory() { var usage = rusage(); getrusage(RUSAGE_SELF, &usage); print("Peak RSS bytes", usage.ru_maxrss) }
