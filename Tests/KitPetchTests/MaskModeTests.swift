import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class MaskModeTests: XCTestCase {
    func testMaskIsTheOnlyToolbarEntryForAllThreeModes() {
        XCTAssertEqual(EditorTool.allCases.filter { $0.rawValue == "遮盖" }, [.mask])
        XCTAssertFalse(EditorTool.allCases.contains { $0.rawValue == "模糊" || $0.symbol == "drop.halffull" })
        XCTAssertEqual(EditorTool.mask.symbol, "square.grid.3x3.fill")
        XCTAssertEqual(EditorMaskMode.allCases, [.solid, .mosaic, .blur])
        XCTAssertNil(EditorMaskMode(kind: .filledRect))
        XCTAssertNil(EditorMaskMode(kind: .text("A")))
    }

    func testModeSwitchesPreserveDefaultsAndIndependentScaledSizes() throws {
        var brush = EditorBrush(tool: .mask)
        let solid = try XCTUnwrap(brush.mark(at: .zero, scale: 2))
        XCTAssertEqual(solid.kind, .solid)
        XCTAssertEqual(solid.ink, .black)
        brush.maskMode = .blur
        brush.blurRadius = 5
        let blur = try XCTUnwrap(brush.mark(at: .zero, scale: 2))
        XCTAssertEqual(blur.kind, .blur)
        XCTAssertEqual(blur.weight, 10)
        brush.maskMode = .mosaic
        brush.block = 20
        let blocks = try XCTUnwrap(brush.mark(at: .zero, scale: 2))
        XCTAssertEqual(blocks.kind, .mosaic)
        XCTAssertEqual(blocks.weight, 40)
        brush.maskMode = .blur
        XCTAssertEqual(brush.mark(at: .zero, scale: 1)?.weight, 5)
        for (mark, mode) in zip([solid, blocks, blur], EditorMaskMode.allCases) {
            XCTAssertEqual(EditorMaskMode(kind: mark.kind), mode)
        }
    }

    @MainActor func testFiltersKeepExistingOpaqueMarkOnTopAndUndoIndependently() throws {
        var document = EditorDocument(image: DesignFixture.note())
        var brush = EditorBrush(tool: .mask)
        func mark() throws -> EditorMark {
            var result = try XCTUnwrap(brush.mark(at: CGPoint(x: 5, y: 5), scale: 1))
            result.b = CGPoint(x: 65, y: 65)
            return result
        }
        let solid = try mark()
        document.put(solid)
        for mode in [EditorMaskMode.blur, .mosaic] {
            brush.maskMode = mode
            document.put(try mark())
            XCTAssertEqual(document.state.layers.last, solid)
        }
        document.undo()
        XCTAssertEqual(document.state.marks.map(\.kind), [.solid, .blur])
        document.undo()
        XCTAssertEqual(document.state.marks, [solid])
        document.redo()
        XCTAssertEqual(document.state.layers.last, solid)
    }

    @MainActor func testBottomMaskControlsFitWithoutMovingAcrossModes() {
        _ = NSApplication.shared
        for height: CGFloat in [440, 720] {
            let layout = ImageEditorLayout(size: CGSize(width: 760, height: height))
            for selected in [false, true] {
                var prior: CGSize?
                for mode in EditorMaskMode.allCases {
                    let options = EditorMaskOptions(mode: .constant(mode), ink: .constant(.black),
                                                    block: .constant(14), blurRadius: .constant(9),
                                                    compact: layout.compact, delete: selected ? {} : nil)
                    let size = NSHostingView(rootView: options).fittingSize
                    XCTAssertGreaterThan(size.width, 420)
                    XCTAssertLessThanOrEqual(size.width, layout.viewport.width)
                    XCTAssertLessThanOrEqual(size.height, layout.styleHeight)
                    if let prior { XCTAssertEqual(size, prior) }
                    prior = size
                }
            }
        }
    }

    @MainActor func testChangingSelectedMaskPreservesGeometryInkAndUndo() throws {
        var document = EditorDocument(image: DesignFixture.schedule(scale: 4))
        let brush = EditorBrush(tool: .select, block: 20, blurRadius: 5)
        let mark = EditorMark(kind: .solid, a: CGPoint(x: 41, y: 69), b: CGPoint(x: 20, y: 22),
                              ink: .orange, weight: 4)
        let other = EditorMark(kind: .rect, a: .zero, b: CGPoint(x: 50, y: 50),
                               ink: .red, weight: 12)
        document.put(mark)
        document.put(other)
        let initial = document.state
        document.changeMask(other.id, to: .mosaic, using: brush)
        document.changeMask(mark.id, to: .solid, using: brush)
        XCTAssertEqual(document.state, initial)
        document.changeMask(mark.id, to: .mosaic, using: brush)
        let mosaic = try XCTUnwrap(document.state.marks.first)
        XCTAssertEqual(mosaic.id, mark.id)
        XCTAssertEqual(mosaic.kind, .mosaic)
        XCTAssertEqual(mosaic.weight, 80)
        XCTAssertEqual(mosaic.bounds, mark.bounds)
        document.changeMask(mark.id, to: .blur, using: brush)
        XCTAssertEqual(document.state.marks.first?.kind, .blur)
        XCTAssertEqual(document.state.marks.first?.weight, 20)
        document.changeMask(mark.id, to: .solid, using: brush)
        XCTAssertEqual(document.state, initial)
        XCTAssertEqual(document.state.layers.last, mark)
        document.undo()
        XCTAssertEqual(document.state.marks.first?.kind, .blur)
        document.undo()
        XCTAssertEqual(document.state.marks, [mosaic, other])
        document.undo()
        XCTAssertEqual(document.state, initial)
        document.redo()
        XCTAssertEqual(document.state.marks, [mosaic, other])
    }

    func testTextIconUsesAnExplicitLatinGlyph() {
        XCTAssertEqual(EditorTool.text.symbol, "t.square")
    }
}
