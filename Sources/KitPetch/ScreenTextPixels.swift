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
                    guard p[0] > 125, Int(p[0]) - Int(max(p[1], p[2])) > 18,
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
        // If there is also a lighter glyph outside the ink box, retain the full selection.
        guard x0 - lightLeft <= 2, lightRight - x1 <= 2,
              y0 - lightTop <= 2, lightBottom - y1 <= 2 else { return nil }
        // Leave colored text, markup and ambiguous graphics on the original path.
        if !redRows.isEmpty {
            guard isSpellingLine(redRows, beneath: y0) else { return nil }
            for (y, xs) in redRows {
                for x in xs {
                    let p = bytes + (y * w + x) * 4
                    p[0] = 255; p[1] = 255; p[2] = 255
                }
            }
        }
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

    private static func isSpellingLine(_ rows: [Int: [Int]], beneath top: Int) -> Bool {
        guard let first = rows.keys.min(), let last = rows.keys.max(),
              first >= top + 6, last - first < 12,
              let xs = rows.values.max(by: { $0.count < $1.count }), let start = xs.first else { return false }
        var runs = [(x: start, width: 1)]
        for x in xs.dropFirst() {
            let i = runs.count - 1
            if x == runs[i].x + runs[i].width { runs[i].width += 1 }
            else { runs.append((x, 1)) }
        }
        guard runs.count >= 5, (2...14).contains(runs[0].width) else { return false }
        let step = runs[1].x - start
        guard (3...20).contains(step), step > runs[0].width else { return false }
        return runs.enumerated().allSatisfy { i, run in
            abs(run.x - start - i * step) <= 1 && abs(run.width - runs[0].width) <= 1
        }
    }
}
