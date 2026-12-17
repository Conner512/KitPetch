import AppKit
import XCTest
import SwiftUI
@testable import KitPetch

final class CaptureCardTests: XCTestCase {
    func testRecordingCommandsAreOnlyEnabledForAvailableMedia() {
        for phase in [RecordingInfo.Phase.preparing, .ready, .exporting, .originalOnly] {
            XCTAssertEqual(PreviewAction.copy.availableForRecording(phase), phase == .ready)
            XCTAssertEqual(PreviewAction.edit.availableForRecording(phase), phase == .ready)
            XCTAssertEqual(PreviewAction.save.availableForRecording(phase), phase == .ready || phase == .originalOnly)
            XCTAssertFalse(PreviewAction.pin.availableForRecording(phase))
            XCTAssertFalse(PreviewAction.compare.availableForRecording(phase))
        }
    }

    func testPendingCaptureDoesNotExpireOrClaimCopySuccess() {
        let pending = CaptureOutcome(copyStatus: nil)
        let failed = CaptureOutcome(copyStatus: nil, copyFailed: true)
        XCTAssertEqual(pending.title, "截图完成")
        XCTAssertEqual(failed.title, "复制失败")
        for outcome in [pending, failed] {
            XCTAssertTrue(outcome.needsOutput)
            XCTAssertFalse(outcome.shouldTimeOut(seconds: 1, interacting: false))
            XCTAssertFalse(outcome.shouldTimeOut(seconds: 60, interacting: true))
        }
        let saved = CaptureOutcome(copyStatus: nil, copyFailed: true, saved: true)
        XCTAssertFalse(saved.needsOutput)
        XCTAssertEqual(saved.title, "复制失败 · 已保存")
        XCTAssertTrue(saved.shouldTimeOut(seconds: 1, interacting: false))
    }

    func testCopyIsIndependentOfHistoryAndTimeoutRespectsInteraction() {
        for result in [ShotCopyStatus.recorded, .disabled, .paused, .excluded, .failed] {
            let outcome = CaptureOutcome(copyStatus: result)
            XCTAssertEqual(outcome.title, result.rawValue)
            XCTAssertFalse(outcome.needsOutput)
            XCTAssertTrue(outcome.shouldTimeOut(seconds: 5, interacting: false))
            XCTAssertFalse(outcome.shouldTimeOut(seconds: 5, interacting: true))
            XCTAssertFalse(outcome.shouldTimeOut(seconds: 0, interacting: false))
        }
    }

    func testAllPreviewSlotsHaveTheSameSizeAtBothScreenEdges() {
        for frame in [CGRect(x: -1920, y: 40, width: 1920, height: 960),
                      CGRect(x: 12, y: 1080, width: 320, height: 265)] {
            let left = CapturePreviewLayout.frame(in: frame, onLeft: true)
            let right = CapturePreviewLayout.frame(in: frame, onLeft: false)
            XCTAssertTrue(frame.contains(left) && frame.contains(right))
            XCTAssertEqual(left.minX - frame.minX, frame.maxX - right.maxX, accuracy: 0.01)
            XCTAssertEqual(left.minY, right.minY)
            XCTAssertEqual(left.size, right.size)
            XCTAssertEqual(right.size, CGSize(width: 210, height: 150))
        }
    }

    @MainActor func testRecordingPreviewUsesTheSameEditGlyphAsScreenshots() throws {
        _ = NSApplication.shared
        let size = CapturePreviewLayout.size
        let poster = DesignFixture.schedule()
        func editMask(_ format: RecordingFormat?) throws -> [Bool] {
            let media = format.map { RecordingInfo(format: $0, duration: 4, phase: .ready) }
            let card = CaptureCard(image: poster, copyStatus: nil, hovered: true,
                                   recording: media, action: { _ in }, dismiss: {})
                .frame(width: size.width, height: size.height)
            let renderer = ImageRenderer(content: card)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            // The first command is centered at x=54 in the four-button strip
            // and x=114 in the right-aligned recording controls.
            let x = format == nil ? 54 : 114
            let y = Int(size.height) - 28
            var mask = [Bool]()
            for row in (y-10)*2..<(y+10)*2 {
                for col in (x-10)*2..<(x+10)*2 {
                    let color = try XCTUnwrap(bitmap.colorAt(x: col, y: row)?.usingColorSpace(.sRGB))
                    mask.append(color.redComponent > 0.60)
                }
            }
            return mask
        }
        let pencil = try editMask(nil)
        XCTAssertGreaterThan(pencil.filter { $0 }.count, 40)
        XCTAssertLessThan(pencil.filter { $0 }.count, 600)
        for format in [RecordingFormat.gif, .mp4, .mov] {
            let recording = try editMask(format)
            XCTAssertLessThan(zip(pencil, recording).filter { $0 != $1 }.count, 12)
        }
    }

    @MainActor func testRecordingCardsLeaveSpaceBetweenPlaybackAndFileActions() throws {
        _ = NSApplication.shared
        let size = CapturePreviewLayout.size
        let cards = HStack(spacing: 22) {
            ForEach([RecordingFormat.gif, .mp4], id: \.self) { format in
                CaptureCard(image: format == .gif ? DesignFixture.schedule() : DesignFixture.note(),
                            copyStatus: nil, hovered: true,
                            recording: .init(format: format, duration: format == .gif ? 6 : 4, phase: .ready),
                            action: { _ in }, dismiss: {})
                    .frame(width: size.width, height: size.height)
                    .shadow(color: .black.opacity(0.15), radius: 9, y: 4)
            }
        }
        .padding(28)
        .background(LinearGradient(colors: [Color(red: 0.72, green: 0.84, blue: 1),
                                           Color(red: 0.88, green: 0.85, blue: 0.97)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: cards)
        renderer.scale = 2
        let photo = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        for left in [28, 28 + Int(size.width) + 22] {
            let y = 2 * (28 + Int(size.height) - 28)
            func light(_ x: Int) throws -> CGFloat {
                try XCTUnwrap(photo.colorAt(x: 2 * (x + left), y: y)?.usingColorSpace(.sRGB)).redComponent
            }
            XCTAssertLessThan(try light(86), 0.5)
            XCTAssertGreaterThan(try light(92), 0.7)
            XCTAssertLessThan(try light(98), 0.5)
        }
        if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let destination = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let data = try XCTUnwrap(photo.representation(using: .png, properties: [:]))
            try data.write(to: destination.appendingPathComponent("RecordingCards.png"), options: .atomic)
        }
    }

    @MainActor func testHoverChangesOnlyTheOverlayAndSuccessHasNoBanner() async throws {
        _ = NSApplication.shared
        let image = DesignFixture.note()
        let rect = CGRect(origin: .zero, size: CapturePreviewLayout.size)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func draw(_ status: ShotCopyStatus?, hover: Bool) async throws -> Data {
            let card = CaptureCard(image: image, copyStatus: status, hovered: hover,
                                   action: { _ in }, dismiss: {})
            let host = NSHostingView(rootView: card)
            host.sizingOptions = []
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, rect.size)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            if let path = ProcessInfo.processInfo.environment["KITPETCH_CAPTURE_PROOF"] {
                try png.write(to: URL(fileURLWithPath: path + (hover ? "-hover.png" : "-idle.png")))
            }
            return png
        }
        let copied = try await draw(.recorded, hover: false)
        let pending = try await draw(nil, hover: false)
        let controls = try await draw(.recorded, hover: true)
        XCTAssertEqual(copied, pending)
        XCTAssertNotEqual(copied, controls)
    }
}
