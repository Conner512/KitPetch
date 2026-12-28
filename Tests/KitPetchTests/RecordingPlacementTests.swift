import XCTest
import AppKit
@testable import KitPetch

final class RecordingPlacementTests: XCTestCase {
    private let screen = CGRect(x: -1440, y: -240, width: 1440, height: 900)
    private let fixed = RecordingControls.mainSize(menu: false)
    private let menu = RecordingControls.mainSize(menu: true)
    private let tools = RecordingControls.toolsSize
    private let more = RecordingControls.detailsSize
    private let style = CGSize(width: 236, height: 96)

    private func geometry(_ capture: CGRect) -> RecordingLayout {
        RecordingLayout(display: ShelfGeometry(screen: screen), visible: screen.insetBy(dx: 0, dy: 30),
                        selection: capture)
    }

    func testAutomaticUsesExteriorOnAllFourSidesThenMenuAndRespectsOverrides() {
        for target in [screen, screen.insetBy(dx: 14, dy: 50)] {
            let g = geometry(target)
            XCTAssertEqual(g.anchor(mode: .automatic, fixed: fixed, menu: menu).host, .menu)
            let pinned = g.anchor(mode: .fixed, fixed: fixed, menu: menu)
            XCTAssertEqual(pinned.host, .floating)
            XCTAssertEqual(pinned.frame.midX, screen.midX)
            XCTAssertTrue(pinned.draggable)
        }
        for (dx, dy) in [(0, 210), (0, -210), (470, 0), (-470, 0)] {
            let target = screen.intersection(screen.offsetBy(dx: CGFloat(dx), dy: CGFloat(dy)))
            let g = geometry(target)
            for mode in [RecordingPlacement.automatic, .fixed] {
                let bar = g.anchor(mode: mode, fixed: fixed, menu: menu)
                XCTAssertEqual(bar.host, .pinned)
                XCTAssertTrue(g.safe.contains(bar.frame))
                XCTAssertFalse(target.intersects(bar.frame))
                XCTAssertFalse(bar.draggable)
            }
            let top = g.anchor(mode: .menu, fixed: fixed, menu: menu)
            XCTAssertEqual(top.host, .menu)
            XCTAssertEqual(top.frame.midX, screen.midX)
            XCTAssertEqual(top.frame.maxY, g.safe.maxY)
        }
    }

    func testBetterExteriorEdgeAvoidsCoveringTheCaptureWhenToolsOpen() {
        let g = geometry(CGRect(x: -1290, y: -70, width: 1100, height: 300))
        let bar = g.anchor(mode: .automatic, fixed: fixed, menu: menu, tools: tools, reserve: more)
        XCTAssertEqual(bar.host, .pinned)
        XCTAssertGreaterThan(bar.frame.minY, g.selection.maxY)
        let stack = g.stack(at: bar.frame, tools: tools, detail: more, reserve: more,
                            annotating: true, previous: nil)
        XCTAssertTrue(stack.above)
        XCTAssertFalse(stack.tools.intersects(g.selection))
        XCTAssertFalse(stack.detail.intersects(g.selection))
    }

    func testGroupedChildrenAtEveryAnchorAndSubmenuHeight() {
        let g = geometry(screen.insetBy(dx: 90, dy: 100))
        for y in stride(from: screen.minY - 20, through: screen.maxY + 20, by: 17) {
            for x in [screen.minX, screen.midX, screen.maxX] {
                let main = CGRect(origin: CGPoint(x: x, y: y), size: fixed)
                let a = g.stack(at: main, tools: tools, detail: more, reserve: more, annotating: true, previous: nil)
                let b = g.stack(at: main, tools: tools, detail: style, reserve: more, annotating: true, previous: a.above)
                let c = g.stack(at: main, tools: tools, detail: CGSize(width: 236, height: 52),
                                reserve: more, annotating: true, previous: b.above)
                for stack in [a, b, c] {
                    XCTAssertEqual(a.main, stack.main)
                    XCTAssertEqual(a.tools, stack.tools)
                    XCTAssertEqual(a.above, stack.above)
                    for rect in [stack.main, stack.tools, stack.detail] { XCTAssertTrue(g.safe.contains(rect)) }
                    XCTAssertEqual(stack.tools.midX, stack.detail.midX)
                    if stack.above {
                        XCTAssertEqual(stack.tools.minY - stack.main.maxY, 9)
                        XCTAssertEqual(stack.detail.minY - stack.tools.maxY, 8)
                    } else {
                        XCTAssertEqual(stack.main.minY - stack.tools.maxY, 9)
                        XCTAssertEqual(stack.tools.minY - stack.detail.maxY, 8)
                    }
                }
            }
        }
    }

    func testFullStackOverridesSingleRowAndPrefersLowerOcclusion() {
        let target = CGRect(x: -1200, y: 140, width: 940, height: 420)
        let g = geometry(target)
        func up(_ y: CGFloat) -> Bool {
            g.stack(at: CGRect(x: -820, y: y, width: fixed.width, height: fixed.height), tools: tools, detail: more,
                    reserve: more, annotating: true, previous: nil).above
        }
        XCTAssertTrue(up(-55))   // enough below for pens, but not for More
        XCTAssertFalse(up(66))   // both fit, lower side avoids recording area
        XCTAssertFalse(up(540))
    }

    func testTightMidpointPreservesSideUntilEnoughMovement() {
        let small = CGRect(x: 0, y: 0, width: 860, height: 500)
        let g = RecordingLayout(display: ShelfGeometry(screen: small), visible: small, selection: small)
        func stack(_ y: CGFloat, previous: Bool) -> RecordingLayout.Stack {
            g.stack(at: CGRect(x: 220, y: g.safe.midY - 29 + y, width: fixed.width, height: fixed.height),
                    tools: tools, detail: more, reserve: more, annotating: true, previous: previous)
        }
        XCTAssertFalse(stack(-3, previous: false).above)
        XCTAssertTrue(stack(3, previous: true).above)
        XCTAssertTrue(stack(-19, previous: false).above)
        XCTAssertFalse(stack(19, previous: true).above)
        for value in [true, false] { XCTAssertTrue(g.safe.contains(stack(0, previous: value).detail)) }
    }

    func testCapsuleAvoidsNotchAndIndependentShelf() {
        for notch in [false, true] {
            let display = ShelfGeometry(screen: screen, cutout: notch ? 226 : 0,
                                        inset: notch ? 37 : 0, menuHeight: notch ? 38 : 24)
            let g = RecordingLayout(display: display, visible: screen, selection: screen)
            for visible in [false, true] {
                let badge = g.capsule(size: CGSize(width: 82, height: 27), shelfVisible: visible)
                XCTAssertTrue(screen.contains(badge))
                XCTAssertGreaterThanOrEqual(badge.minY, screen.maxY - display.menuHeight)
                if notch || visible {
                    let island = display.frame(display.size(.folded, playing: visible, count: 0))
                    XCTAssertLessThanOrEqual(badge.maxX + 11, island.minX)
                } else { XCTAssertEqual(badge.midX, screen.midX) }
            }
        }
    }

    func testPresentationPillUsesTheFullMenuBandAndKeepsItsTopDuringHover() {
        for band: CGFloat in [22, 24, 30, 33.5, 38, 44] {
            for notch in [false, true] {
                let display = ShelfGeometry(screen: screen, cutout: notch ? 193.5 : 0,
                                            inset: notch ? band : 0, menuHeight: band)
                let layout = RecordingLayout(display: display, visible: screen, selection: screen)
                let rest = layout.presentationPose(contentWidth: 76, hovering: false)
                let over = layout.presentationPose(contentWidth: 76, hovering: true)
                XCTAssertEqual(rest.size.height, band)
                XCTAssertEqual(over.size.height, band + 3)
                XCTAssertEqual(over.size.width, rest.size.width + 8)
                if band == 30 { XCTAssertEqual(rest.size, CGSize(width: 78, height: 30)) }
                let wide = layout.presentationPose(contentWidth: 115, hovering: false)
                XCTAssertGreaterThanOrEqual(wide.size.width, 115)
                let center = layout.capsule(size: wide.size, shelfVisible: true).midX
                let island = display.frame(display.size(.folded, playing: true, count: 0, hovering: true))
                let motion = ShelfMotion(from: rest, to: over, geometry: display)
                for tick in 0...24 {
                    let sample = motion.sample(motion.duration * Double(tick) / 24)
                    let frame = layout.presentationFrame(size: sample.size, centerX: center)
                    XCTAssertEqual(frame.maxY, screen.maxY)
                    XCTAssertEqual(frame.midX, center, accuracy: 1)
                    XCTAssertEqual(sample.radius, frame.height / 2, accuracy: 0.001)
                    XCTAssertTrue(screen.contains(frame))
                    XCTAssertLessThan(frame.maxX, island.minX)
                }
            }
        }
    }

    func testFiveSecondsStartsOnExitAndReentryResets() {
        var timer = RecordingFoldDeadline()
        XCTAssertFalse(timer.shouldFold(at: 1, occupied: true))
        XCTAssertFalse(timer.shouldFold(at: 100, occupied: true))
        XCTAssertFalse(timer.shouldFold(at: 101, occupied: false))
        XCTAssertFalse(timer.shouldFold(at: 105.9, occupied: false))
        XCTAssertFalse(timer.shouldFold(at: 105.95, occupied: true))
        XCTAssertFalse(timer.shouldFold(at: 106, occupied: false))
        XCTAssertFalse(timer.shouldFold(at: 110.99, occupied: false))
        XCTAssertTrue(timer.shouldFold(at: 111, occupied: false))
    }

    func testMissingAndUnrecognizedPlacementPreservePreferences() throws {
        var original = Preferences()
        original.videoFormat = .mov
        original.autoSave = true
        func decode(_ prefs: Preferences) throws -> Preferences {
            try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        }
        XCTAssertEqual(try decode(original).recordingPlacement, .automatic)
        for mode in RecordingPlacement.allCases {
            original.recordingPlacement = mode
            XCTAssertEqual(try decode(original).recordingPlacement, mode)
        }
        let data = try JSONEncoder().encode(original)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["storedRecordingPlacement"] = "future-mode"
        let next = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertEqual(next.recordingPlacement, .automatic)
        XCTAssertTrue(next.autoSave)
        XCTAssertEqual(next.videoFormat, .mov)
    }

    func testWindowClickConvertsQuartzAcrossScreensAndClipsAtDisplayEdge() {
        let g = RegionGeometry(size: screen.size, scale: 2, tool: .video)
        func info(_ rect: CGRect, layer: Int) -> [String: Any] {
            [kCGWindowBounds as String: rect.dictionaryRepresentation, kCGWindowLayer as String: layer]
        }
        let rect = CGRect(x: -400, y: 500, width: 500, height: 300)
        let rows = [info(rect, layer: 25), info(rect, layer: 0)]
        let result = g.windowSelection(at: CGPoint(x: 1100, y: 450), on: screen, primaryTop: 900, windows: rows)
        XCTAssertEqual(result, CGRect(x: 1040, y: 340, width: 400, height: 300))
        XCTAssertNil(g.windowSelection(at: CGPoint(x: 100, y: 450), on: screen, primaryTop: 900, windows: rows))
    }
}
