import CoreGraphics
import Foundation

/// A clipped overlay thumb on a flat document margin. Nothing is removed on
/// shape alone: the next accepted frame has to show the same thumb moving
/// DOWN in viewport coordinates while the document itself moves UP.
struct ScrollIndicator {
    typealias Pixel = SIMD4<UInt8>
    let columns: Range<Int>
    let rows: Range<Int>
    let background: Pixel
    let offset: Int
    let cut: Int

    init?(_ image: CGImage, space: CGColorSpace, offset: Int, cut: Int) {
        let w = min(28, image.width / 12), h = image.height
        guard w >= 8, h >= 96 else { return nil }
        var strip = [Pixel](repeating: .zero, count: w * h)
        let drawn = strip.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: w - image.width, y: 0, width: image.width, height: h))
            return true
        }
        guard drawn else { return nil }

        // Look for a single tall, narrow neutral stroke. Require an opaque,
        // uniform reference margin and two clean ends. Window borders, text,
        // gradients, separators and multiple marks must not become fill pixels.
        func neutral(_ p: Pixel) -> Bool {
            p.w == 255 && max(p.x, p.y, p.z) - min(p.x, p.y, p.z) <= 2
        }
        var left = w, right = 0, first = h, last = 0
        for y in 0..<h {
            let i = y * w, bg = strip[i]
            guard (bg.x >= 245 || bg.x <= 48), neutral(bg), strip[i + 1] == bg else { continue }
            for x in 2..<w where strip[i + x] != bg {
                left = min(left, x)
                right = max(right, x + 1)
                first = min(first, y)
                last = max(last, y + 1)
            }
        }
        guard left >= 3, (1...20).contains(right - left), last - first >= 32,
              first > 0, last < h else { return nil }
        let middle = ((first + last) / 2) * w
        let bg = strip[middle], ink = strip[middle + left]
        guard abs(Int(bg.x) - Int(ink.x)) >= 25, neutral(ink) else { return nil }
        var roundedTop = false, roundedBottom = false
        for y in (first - 1)...last {
            let i = y * w
            guard strip[i + left - 1] == bg else { return nil }
            for x in left..<right {
                let value = strip[i + x]
                if y < first || y == last {
                    guard value == bg else { return nil }
                } else if y - first >= 12 && last - y > 12 {
                    guard value == ink else { return nil }
                } else {
                    guard neutral(value), value.x >= min(ink.x, bg.x), value.x <= max(ink.x, bg.x) else { return nil }
                    if value != ink && value != bg {
                        if y - first < 12 { roundedTop = true } else { roundedBottom = true }
                    }
                }
            }
        }
        guard roundedTop, roundedBottom else { return nil }
        self.columns = (image.width - w + left)..<(image.width - w + right)
        self.rows = first..<last
        self.background = bg
        self.offset = offset
        self.cut = cut
    }

    func follows(_ prior: Self, viewportHeight: Int) -> Bool {
        // If neither mark is in the shared document area we have no
        // evidence either of them moved. They may be two separate rules.
        let delta = offset - prior.offset
        guard prior.rows.upperBound > delta || rows.lowerBound < viewportHeight - delta else { return false }
        let shift = rows.lowerBound - prior.rows.lowerBound
        return columns == prior.columns && background == prior.background &&
            abs(rows.count - prior.rows.count) <= 2 &&
            shift > 0 && rows.upperBound > prior.rows.upperBound && shift <= delta + 2
    }

    // Respect the exact seam on both sides. A full source frame may have
    // contributed only a few rows, particularly during a two-join bridge.
    func clear(_ pixels: UnsafeMutableBufferPointer<Pixel>, width: Int, until end: Int) {
        let first = offset + max(cut, rows.lowerBound)
        let last = min(end, offset + rows.upperBound)
        guard first < last else { return }
        for y in first..<last {
            for x in columns { pixels[y * width + x] = background }
        }
    }
}
