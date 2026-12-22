import AppKit
import XCTest
@testable import KitPetch

@MainActor
final class AssistantFanTests: XCTestCase {
    func testRestingDotHasSoftEdgeAndClickableInteriorInBothAppearances() throws {
        _ = NSApplication.shared
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 52, pixelsHigh: 52,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        for dark in [false, true] {
            context.cgContext.clear(CGRect(x: 0, y: 0, width: 52, height: 52))
            FanArt.launcher(at: CGPoint(x: 26, y: 26), radius: FanLogic.resting, hover: 0, pressed: false, dark: dark)
            context.flushGraphics()
            func alpha(_ dx: Int) -> CGFloat { bitmap.colorAt(x: 26 + dx, y: 26)?.alphaComponent ?? -1 }
            XCTAssertGreaterThan(alpha(0), 0.7)
            for dx in -19...19 { XCTAssertGreaterThan(alpha(dx), 0) }
            if !FanArt.requiresSolid {
                XCTAssertLessThan(alpha(20), 0.2)
                XCTAssertLessThan(alpha(22), alpha(19))
            }
            XCTAssertEqual(alpha(25), 0)
        }
    }

    func testWindowBackingCoversGlassBetweenIconsButNotTheShadow() throws {
        _ = NSApplication.shared
        let pixels = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 424, pixelsHigh: 424,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: pixels))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        let c = context.cgContext
        c.translateBy(x: 212, y: 212)
        for edge: FanEdge? in [nil, .right] {
            let frame = FanFrame(layout: FanLayout(edge: edge, count: 4), expanded: true)
            let outline = FanArt.outline(frame)
            c.clear(CGPoint.zero.box(424))
            FanArt.draw(frame, actions: AssistantPreferences.home, transition: nil, dark: false)
            context.flushGraphics()
            for x in stride(from: -100, through: 100, by: 10) {
                for y in stride(from: -100, through: 100, by: 10) where x * x + y * y < 110 * 110 {
                    let pixel = CGPoint(x: CGFloat(x) + 0.5, y: -CGFloat(y) - 0.5)
                    guard outline.contains(pixel) else { continue }
                    XCTAssertGreaterThan(pixels.colorAt(x: 212 + x, y: 212 + y)?.alphaComponent ?? 0, 0, "Missing coverage at \(pixel), \(frame.layout)")
                }
            }
            if edge != nil {
                XCTAssertEqual(pixels.colorAt(x: 212 + 16, y: 212 + 80)?.alphaComponent, 0)
            }
            XCTAssertEqual(pixels.colorAt(x: 42, y: 42)?.alphaComponent, 0)
        }
    }

    func testReturningToCenterKeepsHomeArtworkButSubmenuShowsBackArrow() throws {
        _ = NSApplication.shared
        func glyph(_ view: FanView) throws -> Data {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 26, pixelsHigh: 26,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 104, bitsPerPixel: 32))
            let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = context
            context.cgContext.translateBy(x: 13 - view.bounds.midX, y: 13 - view.bounds.midY)
            view.draw(view.bounds)
            context.flushGraphics()
            return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        }
        for edge: FanEdge? in [nil, .right] {
            let view = FanView(frame: CGRect(x: 0, y: 0, width: 424, height: 424))
            view.fanLayout = FanLayout(edge: edge)
            view.pages = [[.area, .more], [.window]]
            let center = view.bounds.center
            func settle() { view.tick(ProcessInfo.processInfo.systemUptime + 1) }
            view.present()
            settle()
            view.pointerMoved(to: center + view.fanLayout.direction(0) * view.fanLayout.contentRadius)
            settle()
            let home = try glyph(view)
            view.pointerMoved(to: center)
            settle()
            XCTAssertEqual(view.frameState.hubHover, 1)
            XCTAssertEqual(try glyph(view), home)
            view.activate(1)
            settle()
            XCTAssertNotEqual(try glyph(view), home)
            view.activate(FanFrame.center)
            settle()
            XCTAssertEqual(try glyph(view), home)
            view.activate(FanFrame.center)
            settle()
            XCTAssertFalse(view.open)
        }
    }

    func testScaledPointerMatchesHubAndLiftedSectors() {
        _ = NSApplication.shared
        for scale: CGFloat in [2.0 / 3, 1, 1.17, 1.5] {
            let side = ceil(212 * scale) * 2
            for edge in [nil] + FanEdge.allCases.map(Optional.some) {
                for count in 1...AssistantPreferences.capacity {
                    let view = FanView(frame: CGRect(x: 0, y: 0, width: side, height: side))
                    view.scale = scale
                    view.fanLayout = FanLayout(edge: edge)
                    view.pages = [Array(AssistantAction.allCases.prefix(count))]
                    view.present()
                    view.tick(ProcessInfo.processInfo.systemUptime + 1)
                    let layout = view.fanLayout
                    for i in 0..<count {
                        let axis = layout.direction(i) * scale
                        func point(_ radius: CGFloat) -> CGPoint { view.bounds.center + axis * radius }
                        XCTAssertEqual(view.target(at: point(layout.inner - 2)), FanFrame.center)
                        XCTAssertNil(view.target(at: point(layout.outer + 5)))
                        XCTAssertEqual(view.target(at: point(layout.contentRadius)), i)
                        view.pointerMoved(to: point(layout.contentRadius))
                        view.tick(ProcessInfo.processInfo.systemUptime + 1)
                        if !view.frameState.reduced { XCTAssertEqual(view.target(at: point(layout.outer + 5)), i) }
                        XCTAssertNil(view.target(at: point(layout.outer + FanLogic.lift + 2)))
                    }
                    view.dismiss()
                    view.tick(ProcessInfo.processInfo.systemUptime + 1)
                }
            }
        }
    }

    func testOneThroughSixSectorsShareDrawingAndPointerGeometry() {
        for edge in [nil] + FanEdge.allCases.map(Optional.some) {
            for count in 1...6 {
                let layout = FanLayout(edge: edge, count: count)
                let frame = FanFrame(layout: layout, expanded: true)
                let path = FanArt.outline(frame)
                XCTAssertEqual(frame.feather, 4.5)
                XCTAssertNil(layout.hit(.zero))
                for index in 0..<count {
                    let axis = layout.direction(index)
                    let content = axis * layout.contentRadius
                    let lifted = axis * (layout.outer + 5)
                    XCTAssertEqual(layout.hit(content), index)
                    XCTAssertTrue(path.contains(content))
                    XCTAssertNil(layout.hit(lifted))
                    XCTAssertEqual(layout.hit(lifted, expanded: index), index)
                    var focused = frame
                    focused.highlight(from: frame, to: index, time: 1)
                    XCTAssertTrue(FanArt.outline(focused).contains(lifted))
                    XCTAssertEqual(focused.focus.reduce(0, +), 1)
                    if edge != nil {
                        XCTAssertNil(layout.hit(content * -1))
                        XCTAssertFalse(path.contains(content * -1))
                    }
                }
            }
        }
    }

    func testPlacementKeepsCenterAndAllowsHoveringOnFourEdgesOfExternalDisplay() {
        let screen = CGRect(x: -1680, y: -246, width: 1680, height: 1000)
        for edge in FanEdge.allCases {
            let span = edge.vertical ? screen.width : screen.height
            let along = edge.vertical ? screen.height : screen.width
            let boundary = screen.center - edge.normal * (span / 2)
            let dock = FanPlacement(drop: boundary + edge.normal * 52, in: screen)
            XCTAssertEqual(dock.dockedEdge, edge)
            XCTAssertEqual(dock.center, boundary + edge.normal * 30)
            for distance: CGFloat in [53, 110, 139, 140, 141] {
                let point = boundary + edge.normal * distance
                let placement = FanPlacement(drop: point, in: screen)
                XCTAssertEqual(placement.center, point)
                XCTAssertEqual(placement.layout.edge, distance < 140 ? edge : nil)
            }
            for sign: CGFloat in [-1, 1] {
                let corner = boundary + edge.normal * 8 + edge.along * (sign * (along / 2 - 19))
                let safe = FanPlacement(drop: corner, in: screen)
                XCTAssertEqual(safe.dockedEdge, edge)
                XCTAssertTrue(screen.contains(safe.layout.bounds.offsetBy(dx: safe.center.x, dy: safe.center.y)))
            }
        }
    }

    func testStaggerKeepsSameDirectionWhenClosingAndReducedMotionUsesOpacity() {
        for count in 1...6 {
            let layout = FanLayout(edge: .left, count: count)
            let resting = FanFrame(layout: layout)
            XCTAssertEqual(resting.feather, 2.2)
            let expanded = FanFrame(layout: layout, expanded: true)
            for closing in [false, true] {
                let duration = FanLogic.duration(count, closing: closing)
                XCTAssertLessThan(duration, 0.3)
                let start = closing ? expanded : resting
                var animated = start
                animated.run(from: start, time: FanLogic.stagger / 2, closing: closing)
                XCTAssertNotEqual(animated.amount.first, start.amount.first)
                XCTAssertEqual(animated.amount.dropFirst(), start.amount.dropFirst())
                animated.run(from: start, time: duration, closing: closing)
                let goal = closing ? resting : expanded
                XCTAssertEqual(animated.hubRadius, goal.hubRadius, accuracy: 0.0001)
                XCTAssertEqual(animated.amount.last!, goal.amount.last!, accuracy: 0.0001)
            }
            var fade = resting
            fade.reduced = true
            fade.run(from: resting, time: 0.0425, closing: false)
            XCTAssertEqual(fade.sectorOpacity(count - 1), 0.5, accuracy: 0.0001)
            XCTAssertEqual(fade.visibleRadius(0), layout.outer)
        }
    }

    func testNestedLevelsResizeInPlaceAndDeliverActionOnlyOnceAfterCollapse() {
        _ = NSApplication.shared
        let view = FanView(frame: CGRect(x: 0, y: 0, width: 424, height: 424))
        view.pages = [[.more], [.area, .window, .screen, .scroll, .plain, .more], [.restore, .clipboard]]
        view.fanLayout = FanLayout(edge: .right)
        var actions: [AssistantAction?] = []
        view.onClose = { actions.append($0) }
        func settle() { view.tick(ProcessInfo.processInfo.systemUptime + 1) }

        view.present()
        settle()
        let center = view.bounds.center
        XCTAssertEqual(view.target(at: center), FanFrame.center)
        view.activate(0)
        settle()
        XCTAssertEqual(view.level, 1)
        XCTAssertEqual(view.fanLayout.count, 6)
        XCTAssertEqual(view.fanLayout.edge, .right)
        XCTAssertEqual(view.frameState.hubBack, 1)
        // Clicking twice at More's old position cannot trigger a newly exposed action.
        let samePosition = center + CGPoint(x: -105, y: 0)
        let replacement = view.target(at: samePosition)
        XCTAssertNotNil(replacement)
        view.activate(replacement!)
        XCTAssertTrue(view.open)
        view.activate(5)
        settle()
        XCTAssertEqual(view.level, 2)
        XCTAssertEqual(view.fanLayout.count, 2)
        view.activate(FanFrame.center)
        settle()
        XCTAssertEqual(view.level, 1)
        XCTAssertEqual(view.bounds.center, center)
        view.activate(4)
        XCTAssertTrue(actions.isEmpty)
        settle()
        settle()
        XCTAssertEqual(actions, [.plain])
        XCTAssertEqual(view.level, 1)
        XCTAssertFalse(view.open)
        view.present(level: 2)
        settle()
        XCTAssertEqual(view.level, 2)
        view.dismiss()
        settle()
        XCTAssertEqual(actions, [.plain, nil])
    }
}
