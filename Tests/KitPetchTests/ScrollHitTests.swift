import AppKit
import XCTest
@testable import KitPetch

/// The visible rectangle of an overlay does not tell us whether it consumes
/// mouse input. Simulate the WindowServer list and the native hit independently.
final class ScrollHitTests: XCTestCase {
    private typealias Row = [String: Any]
    private let app = pid_t.max
    private let other = pid_t.max - 1
    private let own = pid_t.max - 2
    private let page = CGRect(x: 0, y: 0, width: 900, height: 600)
    private let center = CGPoint(x: 450, y: 300)

    private func row(_ id: Int, _ pid: pid_t, layer: Int = 0, bounds: CGRect? = nil) -> Row {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
         kCGWindowLayer as String: layer, kCGWindowAlpha as String: 1,
         kCGWindowBounds as String: (bounds ?? page).dictionaryRepresentation]
    }

    @MainActor private func resolve(_ rows: [Row], hit: Int, ax: ScrollAXWindow? = nil,
                                    owner: ScrollWindow.Owner = .regular) -> ScrollWindow? {
        ScrollWindow.resolve(at: center, primaryTop: 600, in: rows, ownPID: own,
                             transparentControls: [], hit: { _, _ in hit },
                             owner: { _ in owner }, accessibility: { ax })
    }

    @MainActor private func allowed(_ result: ScrollWindow?) -> Bool {
        guard let target = result else { return false }
        return target.canScroll(frontPID: target.pid, visible: target, permitted: true)
    }

    @MainActor func testNativeHitBypassesOnlyClickThroughOverlaysOnDisplayAboveLeft() throws {
        let display = CGRect(x: -1440, y: 900, width: 1440, height: 900)
        let selection = CGRect(x: 100, y: 140.5, width: 602.5, height: 412.5)
        let viewport = try XCTUnwrap(ScrollViewport(selection: selection, display: display,
                                                    primaryTop: 900, scale: 2))
        let bounds = CGRect(x: -1320, y: -790, width: 900, height: 730)
        let rows = [row(30, own, layer: 25, bounds: bounds),
                    row(29, other, layer: 31, bounds: bounds),
                    row(17, app, layer: 8, bounds: bounds)]
        var queries = [Int]()
        let target = try XCTUnwrap(ScrollWindow.resolve(at: viewport.center, primaryTop: 900,
            in: rows, ownPID: own, transparentControls: [30], hit: { point, below in
                XCTAssertEqual(point, CGPoint(x: -1038.75, y: 1246.75))
                queries.append(below)
                return below == 0 ? 30 : 17
            }, owner: { _ in .regular }, accessibility: { nil }))
        XCTAssertEqual(queries, [0, 30])
        XCTAssertEqual(target.id, 17)
        XCTAssertEqual(target.pid, app)
        XCTAssertTrue(allowed(target))
    }

    @MainActor func testKitPetchToolbarBlocksContentEvenWithAnAXMatchBelow() {
        let rows = [row(23, own, layer: 25), row(17, app)]
        let ax = ScrollAXWindow(pid: app, bounds: page)
        XCTAssertFalse(allowed(resolve(rows, hit: 23, ax: ax)))
    }

    @MainActor func testInteractiveMenuCannotBeSkippedToReachUnderlyingDocument() {
        let ax = ScrollAXWindow(pid: app, bounds: page)
        for level in [NSWindow.Level.popUpMenu, .screenSaver] {
            let rows = [row(29, other, layer: level.rawValue), row(17, app)]
            XCTAssertFalse(allowed(resolve(rows, hit: 29, ax: ax)))
            XCTAssertFalse(allowed(resolve(rows, hit: 29, ax: .init(pid: other, bounds: page))))
        }
    }

    @MainActor func testOnlyMatchingAXWindowEnablesElevatedContent() {
        let rows = [row(17, app, layer: 25)]
        XCTAssertFalse(allowed(resolve(rows, hit: 17)))
        XCTAssertFalse(allowed(resolve(rows, hit: 17, ax: .init(pid: other, bounds: page))))
        XCTAssertFalse(allowed(resolve(rows, hit: 17, ax: .init(pid: app, bounds: page.offsetBy(dx: 75, dy: 0)))))
        XCTAssertTrue(allowed(resolve(rows, hit: 17, ax: .init(pid: app, bounds: page))))
    }

    @MainActor func testMissingNativeHitRequiresEvidenceForTheFrontCandidate() {
        let ax = ScrollAXWindow(pid: app, bounds: page)
        XCTAssertFalse(allowed(resolve([row(17, app)], hit: 0)))
        XCTAssertTrue(allowed(resolve([row(17, app)], hit: 0, ax: ax)))
        XCTAssertFalse(allowed(resolve([row(17, app)], hit: 0, ax: ax, owner: .system)))
        XCTAssertFalse(allowed(resolve([row(23, other, layer: 25), row(17, app)], hit: 0, ax: ax)))
    }

    @MainActor func testAccessoryPanelCannotClaimElevatedContentWithoutAXEvidence() {
        let rows = [row(17, app, layer: 8)]
        XCTAssertFalse(allowed(resolve(rows, hit: 17, owner: .accessory)))
        XCTAssertTrue(allowed(resolve(rows, hit: 17, ax: .init(pid: app, bounds: page), owner: .accessory)))
    }

    @MainActor func testInvalidOrUnresolvedHitsNeverAliasAnotherWindow() {
        let rows = [row(17, app)]
        for id in [-1, 0x1_0000_0011, Int.max, 777] {
            XCTAssertFalse(allowed(resolve(rows, hit: id)), "invalid hit \(id)")
        }
        XCTAssertFalse(allowed(resolve(rows, hit: 17, owner: .system)))
        XCTAssertFalse(allowed(resolve([row(17, 0)], hit: 17)))
        XCTAssertFalse(allowed(resolve([row(17, app, bounds: page.offsetBy(dx: 901, dy: 0))], hit: 17)))
    }

    @MainActor func testRevalidationPermitsLevelChangeButRejectsWindowOrProcessChange() throws {
        let initial = try XCTUnwrap(resolve([row(17, app, layer: 8)], hit: 17))
        let normal = try XCTUnwrap(resolve([row(17, app)], hit: 17))
        XCTAssertTrue(initial.canScroll(frontPID: app, visible: normal, permitted: true))
        XCTAssertFalse(initial.canScroll(frontPID: other, visible: normal, permitted: true))
        XCTAssertFalse(initial.canScroll(frontPID: app, visible: normal, permitted: false))
        let blocked = resolve([row(17, app, layer: 25)], hit: 17)
        XCTAssertFalse(initial.canScroll(frontPID: app, visible: blocked, permitted: true))
        for visible in [resolve([row(18, app)], hit: 18), resolve([row(17, other)], hit: 17),
                        resolve([row(17, app, bounds: page.offsetBy(dx: 30, dy: 0))], hit: 17)] {
            XCTAssertFalse(initial.canScroll(frontPID: app, visible: visible, permitted: true))
        }
    }

    @MainActor func testNonstandardLayerReachesWheelDriverAndRechecksBeforeDispatch() throws {
        let viewport = try XCTUnwrap(ScrollViewport(selection: page, display: page,
                                                    primaryTop: page.height, scale: 2))
        let target = try XCTUnwrap(resolve([row(17, app, layer: 8)], hit: 17))
        let incoming = try XCTUnwrap(resolve([row(12, other)], hit: 12))
        for driver in [ScrollDriver.pixels, .lines] {
            // Never send input to the system or to an actual application.
            var events = [CGEvent]()
            let record: (CGEvent) -> Void = { events.append($0) }
            XCTAssertTrue(driver.send(viewport, to: target, post: record) {
                target.canScroll(frontPID: target.pid, visible: target, permitted: true)
            })
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual(events.first?.type, .scrollWheel)
            XCTAssertEqual(events.first?.location, center)
            var checks = 0
            XCTAssertFalse(driver.send(viewport, to: target, post: record) {
                checks += 1
                return target.canScroll(frontPID: target.pid, visible: checks == 1 ? target : incoming,
                                        permitted: true)
            })
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(events.count, 1)
        }
    }
}
