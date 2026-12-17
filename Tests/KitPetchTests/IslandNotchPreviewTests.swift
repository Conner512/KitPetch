import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

@MainActor
final class IslandNotchPreviewTests: XCTestCase {
    private let geometry = ShelfGeometry(screen: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                         cutout: 180, inset: 32, menuHeight: 38)
    private let width: CGFloat = 536

    func testNotchSilhouettesAndManualSwitch() throws {
        _ = NSApplication.shared
        let idle = ShelfState(), hover = ShelfState(), left = ShelfState(), right = ShelfState()
        for state in [idle, hover, left, right] { state.geometry = geometry }
        hover.presentation = hover.target(.folded, hovering: true)
        left.page = left.preferredPage
        right.remember(.files)
        right.page = right.preferredPage
        XCTAssertEqual(left.page, .music)
        XCTAssertEqual(right.page, .files)
        left.track = IslandSample.track

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = try ["网络拓扑.pdf", "交付清单.xlsx", "现场照片.png", "项目汇报.pptx"].map { name in
            let url = dir.appendingPathComponent(name)
            try Data("Fixture".utf8).write(to: url, options: .withoutOverwriting)
            return url
        }
        XCTAssertTrue(right.tray.add(files))
        right.tray.select(files[0])

        let rest = try sample(idle, height: 82)
        let over = try sample(hover, height: 82)
        checkOutline(rest, points: CGSize(width: 180, height: 38))
        checkOutline(over, points: CGSize(width: 192, height: 41))
        let foldedPlayer = ShelfState()
        foldedPlayer.geometry = geometry
        foldedPlayer.track = IslandSample.track
        let foldedTray = ShelfState()
        foldedTray.geometry = geometry
        foldedTray.remember(.files)
        XCTAssertTrue(foldedTray.tray.add(files))
        let playing = try sample(foldedPlayer, height: 82)
        let stored = try sample(foldedTray, height: 82)
        foldedPlayer.track = AppleMusicTrack(title: "示例", artist: "演示", isPlaying: false)
        let paused = try sample(foldedPlayer, height: 82)
        for frame in [playing, stored, paused] {
            let rep = NSBitmapImageRep(cgImage: frame)
            for x in [frame.width/2, frame.width/2 - 190, frame.width/2 + 190] {
                let edge = Int(geometry.menuHeight * 2)
                let above = try XCTUnwrap(rep.colorAt(x: x, y: edge - 1)?.usingColorSpace(.deviceRGB))
                let below = try XCTUnwrap(rep.colorAt(x: x, y: edge)?.usingColorSpace(.deviceRGB))
                XCTAssertLessThan(above.blueComponent, 0.04)
                XCTAssertGreaterThan(below.blueComponent, 0.40)
            }
        }
        let music = try sample(left, height: 246)
        let tray = try sample(right, height: 246)

        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] else { return }
        let sheet = VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .firstTextBaseline) {
                Text("MacBook 灵动岛").font(.system(size: 24, weight: .bold))
                Spacer()
                Text("刘海宽 180 pt   菜单栏高 38 pt").font(.system(size: 14)).foregroundStyle(.secondary)
            }
            HStack(spacing: 20) {
                panel("默认", "180 × 38 pt", rest)
                panel("指针悬停", "192 × 41 pt", over)
            }
            HStack(spacing: 20) {
                panel("播放中", "与菜单栏等高", playing)
                panel("托盘有文件", "与菜单栏等高", stored)
            }
            HStack(spacing: 20) {
                panel("播放控制", "右上角切换到托盘", music)
                panel("文件托盘", "右上角切换到播放控制", tray)
            }
        }
        .foregroundStyle(Color(red: 0.10, green: 0.13, blue: 0.20))
        .padding(28).background(Color(red: 0.95, green: 0.96, blue: 0.98))
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 2
        let result = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try XCTUnwrap(result.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent("IslandNotch.png"))
    }

    private func sample(_ state: ShelfState, height: CGFloat) throws -> CGImage {
        let pose = state.presentation ?? state.target(state.page)
        XCTAssertLessThan(pose.size.height, height)
        XCTAssertLessThan(pose.size.width, width)
        let desktop = ZStack(alignment: .top) {
            IslandSky()
            HStack(spacing: 12) {
                Image(systemName: "apple.logo")
                Text("访达")
                Spacer()
                Image(systemName: "wifi")
                Image(systemName: "battery.100percent")
                Image(systemName: "switch.2")
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
            .padding(.horizontal, 16).frame(height: geometry.menuHeight)
            .background(.black.opacity(0.16))
            TopShelfView(state: state, tray: state.tray, show: { _ in }, command: { _ in },
                         copy: { _ in }, interactive: false, previewTime: 0.7)
                .shadow(color: .black.opacity(pose.elevation * 0.30), radius: 12, y: 6)
        }
        .frame(width: width, height: height)
        .environment(\.displayScale, 2)
        let renderer = ImageRenderer(content: desktop)
        renderer.scale = 2
        return try XCTUnwrap(renderer.cgImage)
    }

    // Measure the rendered mask along two axes. The desktop and drop shadow
    // remain blue, so neither one can make the silhouette appear larger.
    private func checkOutline(_ sample: CGImage, points: CGSize) {
        let rep = NSBitmapImageRep(cgImage: sample)
        func black(_ x: Int, _ y: Int) -> Bool {
            (rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)?.blueComponent ?? 1) < 0.04
        }
        let mid = sample.width / 2, edge = Int(points.width)
        let row = (0..<sample.width).filter { black($0, 14) }
        let column = (0..<sample.height).filter { black(mid, $0) }
        XCTAssertEqual(row, Array((mid - edge)..<(mid + edge)))
        XCTAssertEqual(column, Array(0..<Int(2 * points.height)))
    }

    private func panel(_ title: String, _ detail: String, _ image: CGImage) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: title).font(.system(size: 16, weight: .semibold))
                Spacer()
                Text(verbatim: detail).monospacedDigit().font(.system(size: 14)).foregroundStyle(.secondary)
            }
            Image(decorative: image, scale: 2)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }.frame(width: width)
    }
}
