import AppKit
import ScreenCaptureKit
import XCTest
@testable import KitPetch

final class CapturePrivacyTests: XCTestCase {
    private let rules: Set<String> = ["example.Secret"]
    private let display = CGRect(x: -500, y: 0, width: 500, height: 300)

    func testSelectedWindowUsesItsOwnAppRegardlessOfFocusOrOtherWindows() {
        let shot = CapturePrivacy(windowOwner: "editor")
        XCTAssertNil(shot.restriction(excluding: rules))
        XCTAssertEqual(shot.source(preferred: "example.Secret"), "editor")
        let selected = CapturePrivacy(windowOwner: "example.SECRET")
        XCTAssertEqual(selected.restriction(excluding: rules), ShotRestriction(.window, ["example.SECRET"]))
        XCTAssertEqual(shot.restriction(excluding: ["KitPetch"], appID: "kitpetch")?.reason, .kitPetch)
    }

    func testUnknownWindowOwnerCannotBypassExclusions() {
        XCTAssertEqual(CapturePrivacy(windowOwner: nil).restriction(excluding: rules)?.reason, .unknownWindow)
        XCTAssertEqual(CapturePrivacy(windowOwner: "").restriction(excluding: rules)?.reason, .unknownWindow)
        XCTAssertNil(CapturePrivacy(windowOwner: "editor").restriction(excluding: rules))
    }

    func testExcludedWindowEnteringTheFarEdgeDuringScrollRemainsProtected() {
        var watch = ScrollExclusionWatch(region: display, excluding: rules, filteredProcesses: [100])
        func row(_ pid: Int, _ x: CGFloat) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: 0,
             kCGWindowBounds as String: CGRect(x: x, y: 10, width: 100, height: 100).dictionaryRepresentation]
        }
        watch.observe([row(100, -40), row(101, 0)]) { _ in XCTFail(); return nil }
        XCTAssertTrue(watch.unverified.isEmpty)
        watch.observe([row(101, 20), row(101, -0.5)]) { _ in "example.Secret" }
        watch.observe([]) { _ in nil }
        var privacy = CapturePrivacy(owners: rules)
        privacy.record(.identical, for: rules)
        XCTAssertEqual(privacy.restriction(excluding: rules, scrollTarget: "editor",
                                           unverifiedScrollApps: watch.unverified)?.reason, .scrollOverlap)
    }

    func testUnrelatedForegroundAndOffScreenWindowsDoNotRestrictTheSelection() {
        let owners = CaptureWindowSource.owners(mode: .area, selected: nil, display: display,
            screenSize: display.size, area: CGRect(x: 0, y: 120, width: 100, height: 150),
            protecting: rules, windows: [
                .init(bundleID: "editor", frame: display),
                .init(bundleID: "example.Secret", frame: display.offsetBy(dx: 101, dy: 0)),
                .init(bundleID: "example.Secret", frame: display, onScreen: false)
            ])
        let privacy = CapturePrivacy(owners: owners)
        XCTAssertTrue(privacy.candidates(in: rules).isEmpty)
        XCTAssertNil(privacy.restriction(excluding: rules))
        XCTAssertEqual(privacy.source(preferred: "example.Secret"), "editor")
    }

    func testExcludedPopoverRequiresIndependentProofAndNewRuleStaysEffective() {
        let owners = CaptureWindowSource.owners(mode: .screen, selected: nil, display: display,
            screenSize: display.size, area: nil, protecting: rules, windows: [
                .init(bundleID: "example.secret", frame: display, layer: 3),
                .init(bundleID: "other", frame: display, layer: 5),
                .init(bundleID: "editor", frame: display)
            ])
        XCTAssertEqual(owners, ["example.secret", "editor"])
        var proof = CapturePrivacy(owners: owners)
        XCTAssertEqual(proof.restriction(excluding: rules)?.reason, .uncertain)
        proof.record(.identical, for: proof.candidates(in: rules))
        XCTAssertNil(proof.restriction(excluding: rules))
        XCTAssertEqual(proof.source(preferred: "example.secret"), "editor")
        XCTAssertEqual(proof.restriction(excluding: rules.union(["EDITOR"]))?.applications, ["editor"])
        XCTAssertEqual(proof.restriction(excluding: rules, scrollTarget: "example.secret")?.reason, .scrollTarget)
    }

    private func pixels(alpha: CGFloat) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8,
            bytesPerRow: 48, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: alpha))
        context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
        return try XCTUnwrap(context.makeImage())
    }

    @MainActor func testHiddenWindowAndTranslucentForegroundAcrossScrollFrames() async throws {
        let flat = try pixels(alpha: 1)
        let translucent = try pixels(alpha: 0.87)
        let grid = StillCaptureGrid(size: CGSize(width: 12, height: 8), area: nil, scale: 1)
        var calls = 0
        let check = OcclusionCheck(candidates: rules) { config, reply in
            XCTAssertEqual(config.width, 12)
            XCTAssertEqual(config.height, 8)
            XCTAssertFalse(config.showsCursor)
            calls += 1
            reply(flat)
        }
        await check.inspect(flat, grid: grid, wideGamut: false)
        XCTAssertEqual(check.result, .identical)
        await check.inspect(flat, grid: grid, wideGamut: false)
        XCTAssertEqual(check.result, .identical)
        await check.inspect(translucent, grid: grid, wideGamut: false)
        await check.inspect(flat, grid: grid, wideGamut: false)
        XCTAssertEqual(check.result, .different)
        XCTAssertEqual(calls, 3)
        var privacy = CapturePrivacy(owners: rules)
        privacy.record(check.result, for: check.candidates)
        XCTAssertEqual(privacy.restriction(excluding: rules, scrollTarget: "editor")?.reason, .scrollOverlap)
        XCTAssertEqual(privacy.restriction(excluding: rules)?.reason, .changed)
    }

    @MainActor func testTimeoutOrInvalidFrameAfterMatchCannotUnlockScroll() async throws {
        let image = try pixels(alpha: 1)
        let grid = StillCaptureGrid(size: CGSize(width: 12, height: 8), area: nil, scale: 1)
        var later: ((CGImage?) -> Void)?
        var inputs = 0
        let check = OcclusionCheck(candidates: rules, deadline: .milliseconds(15)) { _, reply in
            inputs += 1
            if inputs == 1 { reply(image) } else { later = reply }
        }
        await check.inspect(image, grid: grid, wideGamut: false)
        XCTAssertEqual(check.result, .identical)
        await check.inspect(image, grid: grid, wideGamut: false)
        later?(image)
        XCTAssertEqual(check.result, .unavailable)
        let wrongSize = StillCaptureGrid(size: CGSize(width: 10, height: 8), area: nil, scale: 1)
        let invalid = OcclusionCheck(candidates: rules) { _, reply in reply(image) }
        await invalid.inspect(image, grid: wrongSize, wideGamut: false)
        XCTAssertEqual(invalid.result, .unavailable)
    }

    @MainActor func testLockedCardExplainsOwnReasonAndSupplementWithoutPersistingDetails() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let app = AppController(defaults: defaults)
        let before = defaults.dictionaryRepresentation().keys.sorted()
        var messages = [String]()
        app.onToast = { messages.append($0) }
        var restriction = ShotRestriction(.window, rules)
        XCTAssertTrue(restriction.explanation { _ in "示例" }.contains("「示例」"))
        let first = ShotReference(id: nil, restriction: restriction)
        restriction.supplement = true
        let second = ShotReference(id: nil, restriction: restriction)
        app.panels.comparisonBlocked?(first)
        app.panels.comparisonBlocked?(second)
        XCTAssertTrue(first.excluded && second.excluded)
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.first?.contains("example.Secret") == true)
        XCTAssertTrue(messages.last?.contains("补截画面") == true)
        XCTAssertEqual(defaults.dictionaryRepresentation().keys.sorted(), before)
    }
}
