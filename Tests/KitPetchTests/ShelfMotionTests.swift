import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class ShelfMotionTests: XCTestCase {
    let geometry = ShelfGeometry(screen: CGRect(x: -1920, y: 80, width: 1920, height: 1080))

    func testOnlyHoverAndClickCanExceedTheMenuBar() {
        let rest = geometry.pose(.folded, playing: false, count: 0)
        let hover = geometry.pose(.folded, playing: false, count: 0, hovering: true)
        XCTAssertEqual(rest.size, CGSize(width: 78, height: 30))
        XCTAssertEqual(hover.size, CGSize(width: 86, height: 33))
        XCTAssertEqual(rest.reveal, 0)
        XCTAssertEqual(hover.reveal, 0)
        XCTAssertGreaterThan(hover.elevation, rest.elevation)
        for height: CGFloat in [22, 23, 24, 25, 28, 30, 32, 35, 40] {
            var screen = geometry
            screen.menuHeight = height
            let still = screen.pose(.folded, playing: false, count: 0)
            XCTAssertTrue((2.5...2.8).contains(still.size.width / still.size.height))
            XCTAssertLessThan(still.size.width, screen.size(.folded, playing: false, count: 1).width)
            XCTAssertEqual(still.radius, still.size.height / 2)
            XCTAssertEqual(still.size.height, height)
            for (playing, count) in [(false, 0), (true, 0), (false, 4), (true, 1024)] {
                let start = screen.pose(.folded, playing: playing, count: count)
                let end = screen.pose(.folded, playing: playing, count: count, hovering: true)
                XCTAssertEqual(start.size.height, height)
                XCTAssertEqual(end.size.height, height + 3)
                let motion = ShelfMotion(from: start, to: end, geometry: screen)
                for step in 0...12 {
                    let pose = motion.sample(motion.duration * Double(step) / 12)
                    XCTAssertEqual(pose.radius, pose.size.height / 2, accuracy: 0.001)
                    let rect = screen.frame(pose.size)
                    XCTAssertEqual(rect.midX, screen.screen.midX, accuracy: 1)
                    XCTAssertEqual(rect.maxY, screen.screen.maxY, accuracy: 0.001)
                    XCTAssertLessThanOrEqual(rect.height, height + 3)
                }
            }
        }
    }

    func testExpansionHasOneSubtleOvershootAndRetainsTheAnchor() {
        for width in [360.0, 1920] {
            var screen = geometry
            screen.screen.size.width = width
            for page in [ShelfPage.music, .files] {
                let rest = screen.pose(.folded, playing: false, count: 0, hovering: true)
                let open = screen.pose(page, playing: false, count: 0)
                let flight = ShelfMotion(from: rest, to: open, geometry: screen)
                let frames = (0...80).map { flight.sample(Double($0) / 120) }
                XCTAssertEqual(frames.first, rest)
                XCTAssertEqual(frames.last, open)
                let peak = frames.map(\.size.height).max()!
                XCTAssertGreaterThan(peak, open.size.height * 1.02)
                XCTAssertLessThan(peak, open.size.height * 1.07)
                XCTAssertLessThan(flight.sample(0.085).reveal, 0.24)
                XCTAssertEqual(flight.sample(0.24).reveal, 1)
                for frame in frames {
                    let rect = screen.frame(frame.size)
                    XCTAssertEqual(rect.midX, screen.screen.midX, accuracy: 1)
                    XCTAssertEqual(rect.maxY, screen.screen.maxY)
                    XCTAssertTrue(screen.screen.contains(rect))
                    XCTAssertTrue((0...1).contains(frame.reveal))
                }
            }
        }
    }

    func testInterruptedClosingNeverCrossesThroughAnEmptyPanel() {
        let rest = geometry.pose(.folded, playing: false, count: 0)
        let open = geometry.pose(.music, playing: false, count: 0)
        let close = ShelfMotion(from: open, to: rest, geometry: geometry)
        var prior = open
        for frame in 0...60 {
            let pose = close.sample(Double(frame) / 120)
            XCTAssertLessThanOrEqual(pose.size.height, prior.size.height)
            XCTAssertGreaterThanOrEqual(pose.size.height, rest.size.height)
            XCTAssertLessThanOrEqual(pose.reveal, prior.reveal)
            if pose.reveal > 0 { XCTAssertEqual(pose.music, 1) }
            let reverse = ShelfMotion(from: pose, to: open, geometry: geometry)
            XCTAssertEqual(reverse.sample(0), pose)
            XCTAssertEqual(reverse.sample(1), open)
            prior = pose
        }
        XCTAssertEqual(prior, rest)
    }

    func testMovingBetweenCardsKeepsContentMountedAndReduceMotionSkipsResize() {
        let music = geometry.pose(.music, playing: true, count: 0)
        let files = geometry.pose(.files, playing: true, count: 0)
        let switcher = ShelfMotion(from: music, to: files, geometry: geometry)
        let mid = switcher.sample(0.07)
        XCTAssertEqual(mid.reveal, 1)
        XCTAssertTrue((0.4...0.6).contains(mid.music))
        XCTAssertEqual(mid.size.width, music.size.width)
        XCTAssertEqual(mid.size.width, files.size.width)
        XCTAssertGreaterThan(mid.size.height, music.size.height)
        XCTAssertLessThan(mid.size.height, files.size.height)
        let immediate = ShelfMotion(from: mid, to: music, geometry: geometry, reduced: true)
        XCTAssertEqual(immediate.duration, 0)
        XCTAssertEqual(immediate.sample(0), music)
    }

    @MainActor func testPageChoiceRespectsTogglesAndFileReferences() throws {
        let state = ShelfState()
        XCTAssertEqual(state.preferredPage, .music)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(state.tray.add([file]))
        XCTAssertEqual(state.preferredPage, .music)
        state.remember(.files)
        XCTAssertEqual(state.preferredPage, .files)
        state.filesEnabled = false
        XCTAssertEqual(state.preferredPage, .music)
        XCTAssertEqual(state.target(.folded).size.width, 78)
        state.musicEnabled = false
        XCTAssertEqual(state.preferredPage, .folded)
        state.filesEnabled = true
        state.tray.removeSelected()
        XCTAssertEqual(state.preferredPage, .files)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor func testEdgePressAndClosingReversalConsumeEntireClick() throws {
        _ = NSApplication.shared
        let state = ShelfState()
        let rest = state.target(.folded)
        let window = ShelfPanel(contentRect: geometry.frame(rest.size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var received = 0
        window.openIfFolded = {
            guard state.page == .folded else { return false }
            state.page = state.preferredPage
            received += 1
            return true
        }
        let close = ShelfMotion(from: state.target(.music), to: rest, geometry: geometry)
        for pose in [rest, close.sample(0.083)] {
            state.page = .folded
            state.presentation = pose
            window.setFrame(geometry.frame(pose.size), display: false)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
                    location: CGPoint(x: window.frame.width / 2, y: window.frame.height - 1),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            XCTAssertEqual(state.page, .music)
            XCTAssertEqual(state.presentation, pose)
        }
        XCTAssertEqual(received, 2)
        XCTAssertFalse(window.isVisible)
    }

    /// Optional silent demonstration using the same SwiftUI view and sampled
    /// flight as the running panel. No screen, media session or real tray.
    @MainActor func testMotionPreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_ISLAND_FRAMES"] else { return }
        _ = NSApplication.shared
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = try ["交付清单.xlsx", "网络拓扑.pdf", "验收记录.docx", "现场照片.png"].map { name in
            let file = directory.appendingPathComponent(name)
            try Data("Preview".utf8).write(to: file, options: .withoutOverwriting)
            return file
        }
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        let state = ShelfState()
        state.geometry = ShelfGeometry(screen: geometry.screen, cutout: 226, inset: 38, menuHeight: 38)
        let size = CGSize(width: 720, height: 284)
        let idle = state.target(.folded)
        let song = IslandSample.track
        state.track = song
        let playing = state.target(.folded)
        let hover = state.target(.folded, hovering: true)
        let player = state.target(.music)
        let tray = state.target(.files)
        let busy = state.geometry.pose(.folded, playing: true, count: 4)
        let steps: [(Double, ShelfPage, ShelfPose)] = [
            (0, .folded, idle), (0.76, .folded, playing), (1.61, .folded, hover),
            (2.08, .music, player), (3.48, .files, tray), (4.61, .folded, playing),
            (5.84, .files, tray), (7.85, .music, player), (9.25, .folded, busy)
        ]
        for frame in 0..<618 {
            let time = Double(frame) / 60
            state.track = time < 0.76 ? nil : AppleMusicTrack(title: song.title, artist: song.artist,
                isPlaying: true, duration: song.duration, position: 89 + time - 0.76,
                sampledAt: .distantFuture, artwork: song.artwork)
            let i = steps.lastIndex { $0.0 <= time }!
            let (start, page, target) = steps[i]
            let motion = ShelfMotion(from: steps[max(0, i - 1)].2, to: target, geometry: geometry)
            state.page = page
            state.remember(page)
            state.presentation = motion.sample(time - start)
            state.dropping = (5.84..<6.78).contains(time)
            if time >= 6.78 && state.tray.files.isEmpty {
                XCTAssertTrue(state.tray.add(files))
                state.tray.select(files[0])
                state.tray.select(files[1], modifiers: .command)
            }
            try autoreleasepool {
                let scene = Demonstration(state: state, time: time).frame(width: size.width, height: size.height)
                let renderer = ImageRenderer(content: scene)
                renderer.scale = 2
                let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent(String(format: "%04d.png", frame)))
            }
        }
    }
}

private struct Demonstration: View {
    @ObservedObject var state: ShelfState
    let time: Double

    private var point: CGPoint {
        let stops: [(Double, Double, Double)] = [
            (1.11, 437, 193), (1.64, 336, 13), (2.31, 336, 13), (2.93, 445, 92),
            (3.34, 516, 18), (3.74, 516, 18), (4.1, 420, 120), (4.31, 420, 120),
            (4.86, 639, 270), (5.1, 647, 305), (5.92, 359, 13), (6.09, 359, 13),
            (6.69, 350, 115), (7.2, 350, 115), (7.72, 516, 18), (8.13, 516, 18),
            (8.63, 456, 106), (8.95, 456, 106), (9.46, 649, 223)
        ]
        let i = stops.lastIndex { $0.0 <= time } ?? 0
        let (t, x, y) = stops[i]
        guard i+1 < stops.count else { return CGPoint(x: x, y: y) }
        let (t2, x2, y2) = stops[i+1]
        let a = min(1, max(0, (time-t)/(t2-t)))
        let p = a*a*(3-2*a)
        return CGPoint(x: x+(x2-x)*p, y: y+(y2-y)*p)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            IslandSky()
            HStack(spacing: 16) {
                Image(systemName: "apple.logo")
                Text("访达").bold()
                Text("文件")
                Text("编辑")
                Spacer()
                Image(systemName: "wifi")
                Image(systemName: "magnifyingglass")
                Image(systemName: "switch.2")
            }
            .padding(.horizontal, 19).frame(height: state.geometry.menuHeight)
            .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
            .background(.black.opacity(0.14))
            TopShelfView(state: state, tray: state.tray, show: { _ in }, command: { _ in }, copy: { _ in }, interactive: false, previewTime: time)
                .shadow(color: .black.opacity((state.presentation?.elevation ?? 0) * 0.37), radius: 18, y: 8)
            if (5.08..<6.78).contains(time) {
                Image(systemName: "doc.on.doc.fill").font(.system(size: 25)).foregroundStyle(.white)
                    .shadow(radius: 5, y: 2).overlay(alignment: .bottomTrailing) {
                        Text("4").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 18,height: 18).background(.red, in: Circle()).offset(x: 4, y: 4)
                    }.offset(x: point.x + 8, y: point.y + 12)
            }
            Path { outline in
                outline.move(to: .zero)
                for (x, y) in [(0, 15), (3.7, 11.6), (6.8, 18.1), (9.3, 17.0), (6.2, 10.6), (11.7, 10.6)] {
                    outline.addLine(to: CGPoint(x: x, y: y))
                }
                outline.closeSubpath()
            }
            .fill(.black).stroke(.white, style: StrokeStyle(lineWidth: 1.15, lineJoin: .round))
            .frame(width: 12, height: 19)
            .scaleEffect([2.08, 3.48, 7.85].contains { time <= $0 && time > $0 - 0.09 } ? 0.85 : 1,
                         anchor: .topLeading)
            .shadow(color: .black.opacity(0.38), radius: 1, y: 1)
            .offset(x: point.x, y: point.y)
        }.environment(\.displayScale, 2)
    }
}
