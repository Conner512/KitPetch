import AppKit
import XCTest
@testable import KitPetch

private final class PairBoard: ClipboardBoard {
    var changeCount = 0
    var pasteboardItems: [NSPasteboardItem]?
    var clipboardAccessNote: String? { nil }

    func clearContents() -> Int {
        changeCount += 1
        pasteboardItems = []
        return changeCount
    }

    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        changeCount += 1
        pasteboardItems = objects.compactMap { $0 as? NSPasteboardItem }
        return pasteboardItems?.count == objects.count
    }
}

@MainActor final class ComparisonOutputTests: XCTestCase {
    private let earlier = Date(timeIntervalSinceReferenceDate: 12)
    private let later = Date(timeIntervalSinceReferenceDate: 14)

    private func tile(_ width: Int, _ height: Int, blue: Bool) throws -> CGImage {
        let cg = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        cg.setFillColor(red: blue ? 0 : 1, green: 0, blue: blue ? 1 : 0, alpha: 1)
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if blue {
            for x in stride(from: 10, to: 50, by: 2) {
                cg.setFillColor(gray: 1, alpha: 1)
                cg.fill(CGRect(x: x, y: 10, width: 1, height: 40))
            }
        }
        return try XCTUnwrap(cg.makeImage())
    }

    private func session(_ new: CGImage, _ old: CGImage, reversed: Bool = false) -> ComparisonSession {
        let session = ComparisonSession(current: reversed ? old : new, date: reversed ? earlier : later)
        let ref = reversed ? new : old
        let candidate = ComparisonCandidate(id: UUID(), date: reversed ? later : earlier,
                                            width: ref.width, height: ref.height)
        session.candidates = [candidate]
        session.selectedID = candidate.id
        session.old = ref
        return session
    }

    func testEqualUnknownOrUntrustedTimesUseStableNeutralLabels() {
        let a = UUID(), b = UUID()
        for date in [nil, earlier, .distantFuture, .distantPast] {
            let one = ComparisonWorkspace.Order(reference: date, current: earlier, referenceID: a, currentID: b)
            let two = ComparisonWorkspace.Order(reference: earlier, current: date, referenceID: b, currentID: a)
            XCTAssertEqual(one.left, two.right)
            XCTAssertEqual(one.title(.history), "参考")
            XCTAssertEqual(one.title(.current), "当前")
        }
        let dropped = ComparisonWorkspace.Order(reference: nil, current: later)
        XCTAssertEqual(dropped.left, .history)
        XCTAssertEqual(dropped.title(.history), "参考")
        XCTAssertEqual(dropped.title(.current), "当前")
    }

    func testCopyAndExportHaveSameFlattenedPixelsInEitherDirection() async throws {
        _ = NSApplication.shared
        let blue = try tile(160, 120, blue: true), red = try tile(120, 90, blue: false)
        let board = PairBoard()
        let clipboard = ClipboardService(board: board)
        let mask = EditorMark(kind: .solid, a: .init(x: 65, y: 15), b: .init(x: 105, y: 45), ink: .black, weight: 1)
        let mosaic = EditorMark(kind: .mosaic, a: .init(x: 10, y: 10), b: .init(x: 50, y: 50), ink: .black, weight: 12)
        let box = EditorMark(kind: .rect, a: .init(x: 10, y: 25), b: .init(x: 53, y: 70), ink: .green, weight: 6)
        let arrow = EditorMark(kind: .arrow, a: .init(x: 70, y: 74), b: .init(x: 138, y: 74), ink: .white, weight: 5)

        var reference: Data?
        for reversed in [false, true] {
            let session = session(blue, red, reversed: reversed)
            session.copyTarget = clipboard
            var activity = [Bool]()
            session.outputActivity = { activity.append($0) }
            let pair = try XCTUnwrap(session.workspace)
            XCTAssertFalse(session.hasAnnotations)
            let newer: ComparisonWorkspace.Side = reversed ? .history : .current
            XCTAssertEqual(pair.order.left, newer)
            XCTAssertEqual(pair.order.right, newer.other)
            pair.canvas(newer).document.put(arrow)
            pair.canvas(newer).document.put(mosaic)
            pair.canvas(newer.other).document.put(box)
            pair.canvas(newer.other).document.put(mask)
            let label = EditorMark(kind: .text("已更新"), a: .init(x: 60, y: 110), b: .zero,
                                   ink: .white, weight: 14)
            pair.canvas(newer).editText(label)
            XCTAssertTrue(session.hasAnnotations)
            session.renderPair(pair)
            await session.outputTask?.value
            XCTAssertFalse(pair.editingText)
            XCTAssertEqual(pair.document(newer).state.marks.last?.id, label.id)
            let items = try XCTUnwrap(board.pasteboardItems)
            XCTAssertEqual(items.count, 1)
            let item = try XCTUnwrap(items.first)
            XCTAssertEqual(Set(item.types), [.png, .init("app.kitpetch.internal-copy")])
            let png = try XCTUnwrap(item.data(forType: .png))
            if let reference { XCTAssertEqual(reference, png) }
            reference = png

            pair.setLinked(false)
            let size = CGSize(width: 28, height: 18)
            pair.zoom(.history, to: 7, size: size, density: 2)
            pair.pan(.history, by: .init(x: 200, y: -50), size: size, density: 2)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            session.renderPair(pair, savingTo: url)
            await session.outputTask?.value
            XCTAssertEqual(activity, [true, false, true, false])
            XCTAssertEqual(try Data(contentsOf: url), png)
            let result = try XCTUnwrap(NSBitmapImageRep(data: png))
            XCTAssertEqual(result.pixelsWide, 280)
            XCTAssertEqual(result.pixelsHigh, 120)
            func color(_ x: Int, _ y: Int) throws -> NSColor {
                try XCTUnwrap(result.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            }
            XCTAssertGreaterThan(try color(10, 4).blueComponent, 0.98)
            XCTAssertGreaterThan(try color(163, 4).redComponent, 0.98)
            XCTAssertEqual(try color(165, 115).alphaComponent, 0)
            XCTAssertEqual(try color(240, 60).brightnessComponent, 0)
            XCTAssertGreaterThan(try color(170, 42).greenComponent, 0.4)
            XCTAssertGreaterThan(try color(90, 46).redComponent, 0.98)
            XCTAssertEqual(try color(14, 90).redComponent, try color(15, 90).redComponent, accuracy: 0.02)
            XCTAssertGreaterThan(try XCTUnwrap(NSBitmapImageRep(cgImage: red).colorAt(x: 80, y: 60)).redComponent, 0.98)
            session.close()
            XCTAssertFalse(session.hasAnnotations)
        }
    }

    func testOversizedOrStaleRenderNeverClearsTheBoard() async throws {
        let board = PairBoard()
        let clipboard = ClipboardService(board: board)
        XCTAssertTrue(clipboard.write(.text("保留")))
        let generation = board.changeCount
        // The two thin strips are small, but their combined canvas exceeds the budget.
        let tooBig = try session(tile(25_000, 20, blue: false), tile(10, 5_000, blue: false))
        tooBig.copyTarget = clipboard
        var warnings = 0
        tooBig.outputFeedback = { _, warning in if warning { warnings += 1 } }
        tooBig.renderPair(try XCTUnwrap(tooBig.workspace))
        await tooBig.outputTask?.value
        XCTAssertEqual(warnings, 1)
        XCTAssertEqual(board.changeCount, generation)
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "保留")

        let active = try session(tile(400, 300, blue: true), tile(400, 300, blue: false))
        active.copyTarget = clipboard
        let pair = try XCTUnwrap(active.workspace)
        active.renderPair(pair)
        pair.canvas(.history).document.put(EditorMark(kind: .solid, a: .zero,
            b: .init(x: 80, y: 100), ink: .black, weight: 1))
        await active.outputTask?.value
        XCTAssertEqual(board.changeCount, generation)
        active.renderPair(pair)
        XCTAssertTrue(clipboard.write(.text("稍后复制")))
        await active.outputTask?.value
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "稍后复制")
        active.renderPair(pair)
        active.close()
        await active.outputTask?.value
        XCTAssertNil(active.outputTask)
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "稍后复制")
    }

    func testUnfinishedRedactionBlocksCopyUntilMouseUp() async throws {
        _ = NSApplication.shared
        let active = try session(tile(320, 240, blue: true), tile(320, 240, blue: false))
        let pair = try XCTUnwrap(active.workspace)
        pair.choose(.cover)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = ComparisonPane.Surface(frame: CGRect(x: 0, y: 0, width: 360, height: 300))
        window.contentView = view
        view.update(ComparisonPane(pair: pair, side: .current, density: 1))
        let board = PairBoard()
        let clipboard = ClipboardService(board: board)
        active.copyTarget = clipboard
        func event(_ type: NSEvent.EventType, _ xy: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: xy, y: xy), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        view.editor.mouseDown(with: try event(.leftMouseDown, 50))
        view.editor.mouseDragged(with: try event(.leftMouseDragged, 110))
        XCTAssertTrue(pair.drawing)
        active.renderPair(pair)
        XCTAssertNil(active.outputTask)
        XCTAssertEqual(board.changeCount, 0)
        view.editor.mouseUp(with: try event(.leftMouseUp, 110))
        XCTAssertFalse(pair.drawing)
        XCTAssertEqual(pair.document(.current).state.marks.first?.kind, .solid)
        active.renderPair(pair)
        await active.outputTask?.value
        XCTAssertNotNil(board.pasteboardItems?.first?.data(forType: .png))
        XCTAssertFalse(window.isVisible)
    }
}
