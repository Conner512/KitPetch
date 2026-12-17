import ApplicationServices
import XCTest
@testable import KitPetch

final class ScrollAXWindowTests: XCTestCase {
    private let frame = CGRect(x: -1020.5, y: -47.25, width: 815, height: 690)

    func testMatchingAtNonstandardLevelUsesQuartzPointsAndOwner() {
        let candidate = ScrollWindow(id: 90, pid: 51, layer: 8, bounds: frame)
        let rounded = CGRect(x: -1021, y: -47, width: 814.5, height: 690.5)
        XCTAssertTrue(ScrollAXWindow(pid: 51, bounds: rounded).matches(candidate))
        XCTAssertFalse(ScrollAXWindow(pid: 50, bounds: frame).matches(candidate))
        XCTAssertFalse(ScrollAXWindow(pid: 51, bounds: frame.offsetBy(dx: 1.25, dy: 0)).matches(candidate))
        XCTAssertFalse(ScrollAXWindow(pid: 51, bounds: frame.insetBy(dx: 0, dy: 1)).matches(candidate))
    }

    func testInvalidWindowMetadataCannotEstablishIdentity() {
        let hit = ScrollAXWindow(pid: 51, bounds: frame)
        XCTAssertFalse(hit.matches(ScrollWindow(id: 0, pid: 51, layer: 0, bounds: frame)))
        for bad in [CGRect.zero, .null, .infinite, CGRect(x: 0, y: 0, width: -70, height: 90)] {
            let candidate = ScrollWindow(id: 9, pid: 51, layer: 1, bounds: bad)
            XCTAssertFalse(ScrollAXWindow(pid: 51, bounds: bad).matches(candidate))
        }
        let invalid = ScrollWindow(id: 9, pid: 0, layer: 1, bounds: frame)
        XCTAssertFalse(ScrollAXWindow(pid: 0, bounds: frame).matches(invalid))
    }

    func testContentAndTransientRoles() {
        for subrole in [kAXStandardWindowSubrole, kAXFloatingWindowSubrole] {
            for role in [kAXWindowRole, kAXScrollAreaRole, kAXStaticTextRole, kAXTableRole, "AXWebArea"] {
                XCTAssertTrue(ScrollAXWindow.accepts(hitRole: role, hitSubrole: nil,
                    windowRole: kAXWindowRole, windowSubrole: subrole))
            }
        }
        for role in [kAXMenuRole, kAXMenuBarRole, kAXMenuBarItemRole, kAXMenuItemRole,
                     kAXHelpTagRole, kAXDockItemRole, kAXPopoverRole, kAXSheetRole,
                     "AXDesktop", "AXTooltip", kAXSecureTextFieldSubrole] {
            XCTAssertFalse(ScrollAXWindow.accepts(hitRole: role, hitSubrole: nil,
                windowRole: kAXWindowRole, windowSubrole: kAXStandardWindowSubrole))
            XCTAssertFalse(ScrollAXWindow.accepts(hitRole: kAXGroupRole, hitSubrole: role,
                windowRole: kAXWindowRole, windowSubrole: kAXStandardWindowSubrole))
        }
        for subrole in [kAXDialogSubrole, kAXSystemDialogSubrole, kAXSystemFloatingWindowSubrole, nil] {
            XCTAssertFalse(ScrollAXWindow.accepts(hitRole: kAXStaticTextRole, hitSubrole: nil,
                windowRole: kAXWindowRole, windowSubrole: subrole))
        }
        XCTAssertFalse(ScrollAXWindow.accepts(hitRole: kAXStaticTextRole, hitSubrole: nil,
            windowRole: kAXMenuRole, windowSubrole: kAXStandardWindowSubrole))
    }
}
