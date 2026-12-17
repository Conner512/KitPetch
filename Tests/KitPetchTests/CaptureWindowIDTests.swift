import AppKit
import XCTest
@testable import KitPetch

@MainActor private final class TestNumberWindow: NSWindow {
    var fixture: Int?
    override var windowNumber: Int { fixture ?? super.windowNumber }
}

final class CaptureWindowIDTests: XCTestCase {
    func testRejectsOutOfRangeNumbersWithoutTruncatingToAnotherWindow() {
        // All three 0.2.0 reports stopped at the narrowing of 0x1_0000_0000.
        for number in [Int.min, -1, 0, 0x1_0000_0000, 0x1_0000_0001, Int.max] {
            XCTAssertNil(CaptureWindowID.checked(number))
            XCTAssertNil(CaptureWindowID.fromInfo([kCGWindowNumber as String: NSNumber(value: number)]))
        }
        for number in [1, 514, Int(UInt32.max)] {
            XCTAssertEqual(CaptureWindowID.checked(number), UInt32(number))
            XCTAssertEqual(CaptureWindowID.fromInfo([kCGWindowNumber as String: NSNumber(value: number)]), UInt32(number))
        }
        XCTAssertNil(CaptureWindowID.fromInfo([kCGWindowNumber as String: NSNumber(value: 1.25)]))
        XCTAssertNil(CaptureWindowID.fromInfo([:]))
    }

    @MainActor func testSharedPickerAndClickThroughLookupsKeepValidWindows() {
        _ = NSApplication.shared
        let windows = [7, 4_294_967_296, 11, Int.max, 0, -1].map { number in
            let window = TestNumberWindow(contentRect: CGRect(x: 0, y: 0, width: 64, height: 64),
                                          styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = number != 11
            window.fixture = number
            return window
        }
        defer { windows.forEach { $0.fixture = nil; $0.close() } }
        XCTAssertEqual(CaptureWindowID.collect(windows) { _ in true }, [7, 11])
        XCTAssertEqual(CaptureWindowID.collect(windows) { $0.ignoresMouseEvents }, [7])
    }

    func testInvalidTopWindowDoesNotForwardWheelEventsToAValidWindowBelow() {
        func row(_ number: Int, _ pid: Int) -> [String: Any] {
            [kCGWindowNumber as String: number, kCGWindowOwnerPID as String: pid,
             kCGWindowLayer as String: 0, kCGWindowAlpha as String: 1,
             kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 400, height: 300).dictionaryRepresentation]
        }
        let target = row(33, 120)
        for id in [0x1_0000_0000, 0x1_0000_0001, 0, -1] {
            let visible = ScrollWindow.front(at: CGPoint(x: 100, y: 80), in: [row(id, 91), target],
                                             ownPID: 91, transparentControls: [1])
            XCTAssertNil(visible)
        }
    }
}
