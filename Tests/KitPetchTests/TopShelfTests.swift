import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class TopShelfTests: XCTestCase {
    func testTopCenterRemainsAnchoredWithOrWithoutCutout() {
        for bounds in [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                       CGRect(x: -1440, y: 230, width: 1440, height: 900),
                       CGRect(x: 0, y: -400, width: 360, height: 400)] {
            for notch in [false, true] {
                let geometry = ShelfGeometry(screen: bounds, cutout: notch ? 180 : 0, inset: notch ? 32 : 0)
                for page in [ShelfPage.files, .music, .folded] {
                    let size = geometry.size(page, playing: true, count: 2)
                    let rect = geometry.frame(size)
                    XCTAssertEqual(rect.midX, bounds.midX, accuracy: 0.5)
                    XCTAssertEqual(rect.maxY, bounds.maxY)
                    XCTAssertTrue(bounds.contains(rect))
                    if notch { XCTAssertGreaterThan(size.width, geometry.cutout) }
                    if page != .folded { XCTAssertGreaterThan(size.height - geometry.extraHeight, 160) }
                }
            }
        }
    }

    func testActualScreenBandDeterminesCapsuleEvenWithSmallStatusItem() {
        let screen = CGRect(x: -1024, y: 100, width: 1024, height: 768)
        let visible = CGRect(x: -1024, y: 149, width: 1024, height: 689)
        let band = ShelfGeometry.menuBand(frame: screen, visible: visible, statusItem: 22)
        XCTAssertEqual(band, 30)
        XCTAssertEqual(ShelfGeometry.menuBand(frame: screen, visible: screen, statusItem: 22), 30)
        let metrics = ShelfGeometry(screen: screen, menuHeight: band)
        let idle = metrics.pose(.folded, playing: false, count: 0)
        let playing = metrics.pose(.folded, playing: true, count: 0)
        XCTAssertEqual(idle.size, CGSize(width: 78, height: 30))
        XCTAssertEqual(idle.radius, 15)
        XCTAssertEqual(playing.size, CGSize(width: 108, height: 30))
        XCTAssertEqual(playing.radius, idle.radius)
        XCTAssertEqual(metrics.size(.folded, playing: false, count: 1), CGSize(width: 108, height: 30))
        XCTAssertEqual(metrics.size(.folded, playing: true, count: 1024), CGSize(width: 108, height: 30))
        XCTAssertEqual(metrics.frame(playing.size).minY, visible.maxY)
    }

    func testActivityUsesWingsWithoutIncreasingMenuHeight() {
        let metrics = ShelfGeometry(screen: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                    cutout: 180, inset: 32, menuHeight: 38)
        XCTAssertEqual(metrics.extraHeight, 0)
        for (playing, count, wings) in [(false, 0, 0), (true, 0, 84), (false, 1, 84), (true, 1024, 84)] {
            let size = metrics.size(.folded, playing: playing, count: count)
            let hover = metrics.size(.folded, playing: playing, count: count, hovering: true)
            XCTAssertEqual(size.width, metrics.cutout + CGFloat(wings))
            XCTAssertEqual(size.height, 38)
            XCTAssertEqual(hover, CGSize(width: size.width + (wings == 0 ? 22 : 12), height: size.height + 3))
            XCTAssertEqual(metrics.frame(size).maxY, metrics.screen.maxY)
        }
    }

    func testNotchFitsScreenAreasIncludingScaledAndOffsetDisplays() {
        for screen in [CGRect(x: 0, y: 0, width: 1512, height: 982),
                       CGRect(x: -1728, y: 72, width: 1728, height: 1117),
                       CGRect(x: 1920, y: -90, width: 1440, height: 900)] {
            for (width, height): (CGFloat, CGFloat) in [(180, 32), (221, 38), (193.5, 33.5)] {
                let left = CGRect(x: screen.minX, y: screen.maxY - height,
                                  width: floor((screen.width - width) / 2), height: height)
                let right = CGRect(x: left.maxX + width, y: left.minY,
                                   width: screen.maxX - left.maxX - width, height: height)
                let geometry = ShelfGeometry(screen: screen, leftArea: left, rightArea: right,
                                             inset: height, menuHeight: 40)
                let rest = geometry.pose(.folded, playing: false, count: 0)
                let hover = geometry.pose(.folded, playing: false, count: 0, hovering: true)
                let exact = CGRect(x: left.maxX, y: screen.maxY - 40, width: width, height: 40)
                XCTAssertEqual(geometry.frame(rest.size), exact)
                XCTAssertEqual(geometry.frame(hover.size), exact.insetBy(dx: -11, dy: -1.5).offsetBy(dx: 0, dy: -1.5))
                for (start, end) in [(rest, hover), (hover, rest)] {
                    let motion = ShelfMotion(from: start, to: end, geometry: geometry)
                    for i in 0...30 {
                        let pose = motion.sample(motion.duration * Double(i) / 30)
                        let frame = geometry.frame(pose.size)
                        XCTAssertEqual(frame.midX, exact.midX, accuracy: 0.001)
                        XCTAssertEqual(frame.maxY, screen.maxY, accuracy: 0.001)
                        XCTAssertEqual(pose.expansion, 0)
                        XCTAssertTrue((width...(width + 12)).contains(frame.width - 2 * pose.shoulder))
                        XCTAssertTrue((40...43).contains(frame.height))
                    }
                }
                for page in [ShelfPage.files, .music] {
                    XCTAssertEqual(geometry.frame(geometry.size(page, playing: false, count: 0)).midX, exact.midX)
                }
            }
        }
    }

    func testMissingOrInvalidScreenAreasUseTheNormalCapsule() {
        let screen = CGRect(x: 1920, y: 90, width: 1440, height: 900)
        let left = CGRect(x: 1920, y: 958, width: 630, height: 32)
        let right = CGRect(x: 2730, y: 958, width: 630, height: 32)
        for (l, r, h): (CGRect?, CGRect?, CGFloat) in [
            (nil, nil, 0), (left, nil, 32), (nil, right, 32), (left, .zero, 32),
            (left, right, 0), (screen, right, 32), (left, right, .infinity)
        ] {
            let geometry = ShelfGeometry(screen: screen, leftArea: l, rightArea: r, inset: h, menuHeight: 30)
            XCTAssertFalse(geometry.hasNotch)
            let idle = geometry.pose(.folded, playing: false, count: 0)
            XCTAssertEqual(idle.size, CGSize(width: 78, height: 30))
            XCTAssertEqual(geometry.frame(idle.size).midX, screen.midX)
        }
    }

    @MainActor func testCoverReuseAndClearing() throws {
        let state = ShelfState()
        let data = try XCTUnwrap(IslandSample.thumbnail)
        state.track = IslandSample.track
        let cover = try XCTUnwrap(state.cover)
        state.track = .init(title: "夏日海岸", artist: "示例专辑", isPlaying: false, artwork: data)
        XCTAssertTrue(state.cover === cover)
        state.track = .init(title: "另一首", artist: "示例专辑", isPlaying: true)
        XCTAssertNil(state.cover)
        state.track = IslandSample.track
        state.track = nil
        XCTAssertNil(state.cover)
    }

    @MainActor func testFileDragHasPriorityOverPlayingTrack() {
        let shelf = TopShelfController(defaults: nil)
        let state = shelf.state
        state.track = .init(title: "示例曲目", artist: "演示艺人", isPlaying: true)
        XCTAssertEqual(state.preferredPage, .music)
        shelf.beginDrop()
        XCTAssertTrue(state.dropping)
        XCTAssertEqual(state.preferredPage, .files)
        shelf.endDrop()
        XCTAssertFalse(state.dropping)
        XCTAssertEqual(state.preferredPage, .music)
        state.track = nil
        XCTAssertEqual(state.preferredPage, .music)
        state.filesEnabled = false
        shelf.beginDrop()
        XCTAssertFalse(state.dropping)
        XCTAssertTrue(state.tray.files.isEmpty)
        shelf.stop()
    }

    @MainActor func testTopShelfRendersWithSyntheticFilesAndTrack() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try ["交付清单.xlsx", "网络拓扑.pdf", "验收记录.docx", "现场照片.png"].map { name in
            let url = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let state = ShelfState()
        let track = IslandSample.track
        XCTAssertNotNil(track.artwork)
        let view = TopShelfView(state: state, tray: state.tray, show: { _ in }, command: { _ in XCTFail() },
                                copy: { _ in XCTFail() })
        for (page, name) in [(ShelfPage.folded, "ShelfIdle"), (.folded, "ShelfFolded"),
                             (.music, "ShelfStopped"), (.music, "ShelfMusic"),
                             (.music, "ShelfSystem"), (.music, "ShelfOutput"),
                             (.files, "ShelfDrop"), (.files, "ShelfFiles"), (.folded, "ShelfCombined")] {
            state.track = name == "ShelfIdle" || name == "ShelfStopped" ? nil : track
            if name == "ShelfSystem" || name == "ShelfOutput" {
                var choice = PlaybackSelection()
                let app = OutputApp(pid: -1, bundleID: "test.kitpetch.player", name: "示例播放器")
                if name == "ShelfOutput" {
                    // A real unnamed system session can lack controls.
                    choice.updateSystem(.init(app: app, isPlaying: true, track: nil, canControl: false))
                } else {
                    choice.updateSystem(.init(app: app, isPlaying: track.isPlaying, track: track))
                }
                state.display(choice.resolve(.system))
                XCTAssertEqual(state.cover != nil, name == "ShelfSystem")
                XCTAssertEqual(state.item.route == .unavailable, name == "ShelfOutput")
            }
            XCTAssertEqual(state.cover != nil, state.track?.artwork != nil)
            state.page = page
            state.dropping = name == "ShelfDrop"
            if name == "ShelfFiles" {
                XCTAssertTrue(state.tray.add(files))
                state.tray.select(files[0])
                state.tray.select(files[1], modifiers: .command)
            }
            let size = state.size
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(90))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, size)
            XCTAssertFalse(window.isVisible)
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width)*2,
                pixelsHigh: Int(size.height)*2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, page == .folded ? 400 : 3500)
            if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                let dir = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                // ImageRenderer draws text at the requested scale on Macs
                // without a Retina display. Omit only AppKit drag targets.
                var artwork = view
                artwork.interactive = false
                artwork.previewTime = 0.7
                let renderer = ImageRenderer(content: artwork.frame(width: size.width, height: size.height))
                renderer.scale = 2
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: dir.appendingPathComponent(name + ".png"))
            }
        }
    }
}
