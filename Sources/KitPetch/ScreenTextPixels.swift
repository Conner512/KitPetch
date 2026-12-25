import CoreGraphics
import Foundation

/// Small, high-contrast text selections are sensitive to the amount of whitespace
/// Vision sees. Keep the glyphs at 1:1, supplying a consistent paper margin without
/// ever capturing pixels outside the selected rectangle.
enum ScreenTextPixels {
    static func prepared(_ input: CGImage) -> CGImage? {
        let w = input.width, h = input.height
        guard (40...2560).contains(w), (14...1536).contains(h), w * h <= 2_000_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = bitmap(w, h, space), let data = context.data else { return nil }
        context.draw(input, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        // A selection can start just outside the edge of a white document.
        // Accept only an uninterrupted, narrow non-paper strip followed by
        // a blank gutter. Do not guess whether an isolated stroke is a caret.
        func coverage(_ x: Int) -> Int {
            var occupied = 0
            for y in 0..<h {
                let p = bytes + (y * w + x) * 4
                if min(p[0], p[1], p[2]) < 242 { occupied += 1 }
            }
            return occupied
        }
        var left = 0
        while left < min(w / 12, 40), coverage(left) * 100 >= h * 97 { left += 1 }
        if left > 0 {
            let gutter = (left..<(left + 3)).allSatisfy { coverage($0) * 10 <= h }
            // Do not consume a black vertical bar from tightly cropped code.
            let colored = (0..<left).contains { x in
                let pixel = bytes + (h / 2 * w + x) * 4
                return max(pixel[0], pixel[1], pixel[2]) - min(pixel[0], pixel[1], pixel[2]) > 18
            }
            if !gutter || !colored { left = 0 }
        }

        let top = rulerEnd(bytes, width: w, height: h, left: left)
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        var paper = 0
        var lightLeft = w, lightTop = h, lightRight = -1, lightBottom = -1
        var redRows = [Int: [Int]]()
        var redCount = 0
        for y in top..<h {
            for x in left..<w {
                let p = bytes + (y * w + x) * 4
                guard p[3] == 255 else { return nil }
                let low = min(p[0], p[1], p[2]), high = max(p[0], p[1], p[2])
                if low >= 242 { paper += 1; continue }
                if high - low > 18 {
                    // A translucent dot over a descender can be nearly black.
                    // Defer classification until the complete pattern is known.
                    guard Int(p[0]) - Int(max(p[1], p[2])) > 18,
                          abs(Int(p[1]) - Int(p[2])) < 36, redCount < 8192 else { return nil }
                    redRows[y, default: []].append(x)
                    redCount += 1
                } else if high < 210 {
                    lightLeft = min(lightLeft, x); lightRight = max(lightRight, x)
                    lightTop = min(lightTop, y); lightBottom = max(lightBottom, y)
                    if high < 160 {
                        x0 = min(x0, x); x1 = max(x1, x)
                        y0 = min(y0, y); y1 = max(y1, y)
                    }
                }
            }
        }
        guard paper * 10 >= (w - left) * (h - top) * 6, x1 - x0 >= 10, y1 - y0 >= 7 else { return nil }
        // Leave colored text, markup and ambiguous graphics on the original path.
        if !redRows.isEmpty {
            guard isSpellingLine(redRows, beneath: y0, pixels: bytes, width: w) else { return nil }
            for (y, xs) in redRows {
                for x in xs {
                    let p = bytes + (y * w + x) * 4
                    // AppKit's translucent spelling red is roughly (1, .23, .19)
                    // over gray ink. R-B estimates its opacity independently of
                    // the ink. Unblend the ink instead of punching holes in "y".
                    let red = Int(p[0])
                    let remaining = 255 - (red - Int(p[2])) * 5 / 4
                    let gray = red >= 240 || remaining <= 0 ? 255
                        : max(0, 255 - (255 - red) * 255 / remaining)
                    p[0] = UInt8(gray); p[1] = UInt8(gray); p[2] = UInt8(gray)
                    if gray < 160 {
                        x0 = min(x0, x); x1 = max(x1, x)
                        y1 = max(y1, y)
                    }
                }
            }
        }
        // If there is also a lighter glyph outside the ink box, retain the full selection.
        guard x0 - lightLeft <= 2, lightRight - x1 <= 2,
              y0 - lightTop <= 2, lightBottom - y1 <= 2 else { return nil }
        let padding = 16
        let width = x1 - x0 + 1 + 2 * padding
        let height = y1 - y0 + 1 + 2 * padding
        guard let result = bitmap(width, height, space), let destination = result.data else { return nil }
        // Include the antialiased fringe around the dark ink, without resampling.
        let start = max(left, x0 - 2), end = min(w, x1 + 3)
        memset(destination, 255, width * height * 4)
        for y in max(top, y0 - 2)..<min(h, y1 + 3) {
            let offset = (y - y0 + padding) * width + start - x0 + padding
            memcpy(destination + 4 * offset, bytes + 4 * (y * w + start), (end - start) * 4)
        }
        return result.makeImage()
    }

    // Called only on our own 1:1 RGBA paper bitmap. Vision returns word
    // boxes, not exact ink bounds. Require visible paper between the words.
    static func hasWordGap(_ page: CGImage, at x: CGFloat, line: CGRect) -> Bool {
        let minimum = max(4, Int(line.height * 0.22))
        let center = Int(x)
        let top = max(0, Int(line.minY)), end = min(page.height, Int(line.maxY.rounded(.up)))
        guard center >= minimum, center + minimum <= page.width, top < end,
              page.bitsPerPixel == 32, let data = page.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return false }
        defer { withExtendedLifetime(data) {} }
        func blank(_ column: Int) -> Bool {
            (top..<end).allSatisfy { bytes[$0 * page.bytesPerRow + column * 4] >= 200 }
        }
        guard blank(center) else { return false }
        var start = center, stop = center + 1
        while center - start < minimum - 1 && blank(start - 1) { start -= 1 }
        while stop - start < minimum && blank(stop) { stop += 1 }
        return stop - start >= minimum
    }

    // When the top of the selection clips a ruler there are short, evenly
    // spaced marks followed by a full-width light rule and a blank gutter.
    // A single "i", an ordinary heading or a divider alone is insufficient.
    private static func rulerEnd(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int, left: Int) -> Int {
        guard width >= 160, height >= 60 else { return 0 }
        func intensity(_ x: Int, _ y: Int) -> Int {
            let p = pixels + (y * width + x) * 4
            return Int(min(p[0], p[1], p[2]))
        }
        let columns = left..<width
        guard let rule = (0..<min(22, height / 6)).first(where: { y in
            columns.allSatisfy { (212...239).contains(intensity($0, y)) }
        }), rule > 1 else { return 0 }
        var marks = [Int]()
        var last = -20
        for x in columns where (0..<rule).contains(where: { intensity(x, $0) < 155 }) {
            if x - last > 12 { marks.append(x) }
            last = x
        }
        guard marks.count >= 4 else { return 0 }
        let step = marks[1] - marks[0]
        guard step > rule * 2, step >= 32, marks.enumerated().allSatisfy({ i, x in
            abs(x - marks[0] - i * step) <= 4
        }), (rule+4...rule+6).allSatisfy({ y in columns.allSatisfy { intensity($0, y) > 238 } })
        else { return 0 }
        return rule + 4
    }

    private static func bitmap(_ width: Int, _ height: Int, _ space: CGColorSpace) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func isSpellingLine(_ rows: [Int: [Int]], beneath top: Int,
                                       pixels: UnsafePointer<UInt8>, width: Int) -> Bool {
        guard let first = rows.keys.min(), let last = rows.keys.max(),
              first >= top + 6, last - first < 12, rows.count == last - first + 1,
              let xs = rows.values.max(by: { $0.count < $1.count }), let start = xs.first else { return false }
        // Check every row, including the narrow caps of round dots. Unrelated
        // color beside a regular row of dots must not be silently erased.
        func runs(_ xs: [Int]) -> [Range<Int>] {
            var result = [Range<Int>]()
            for x in xs {
                if let previous = result.last, previous.upperBound == x {
                    result[result.count - 1] = previous.lowerBound..<(x + 1)
                } else {
                    result.append(x..<(x + 1))
                }
            }
            return result
        }
        let dots = runs(xs)
        guard dots.count >= 5, (2...14).contains(dots[0].count) else { return false }
        let step = dots[1].lowerBound - start
        guard (3...20).contains(step), step > dots[0].count, rows.count <= step,
              dots.enumerated().allSatisfy({ i, dot in
                  abs(dot.lowerBound - start - i * step) <= 1 && abs(dot.count - dots[0].count) <= 1
              }) else { return false }
        // Require nearby ink above the marks, not a dotted rule on blank paper.
        let above = max(top, first - 2 * step)..<first
        guard xs.contains(where: { x in
            above.contains { y in pixels[(y * width + x) * 4] < 160 }
        }) else { return false }
        for (y, columns) in rows {
            let row = runs(columns)
            guard row.count == dots.count, zip(row, dots).allSatisfy({ run, dot in
                dot.lowerBound <= run.lowerBound && run.upperBound <= dot.upperBound
                    && abs(run.count - row[0].count) <= 1
            }), columns.lazy.filter({ pixels[(y * width + $0) * 4] >= 240 }).count * 3 >= columns.count
            else { return false }
        }
        return true
    }
}
