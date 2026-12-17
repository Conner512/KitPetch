import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

final class IslandIdlePreviewTests: XCTestCase {
    @MainActor func testIdlePillComparison() throws {
        _ = NSApplication.shared
        let before = ShelfState(), after = ShelfState()
        let idle = after.target(.folded)
        var prior = idle
        prior.size = CGSize(width: 72, height: 28)
        prior.radius = 14
        before.presentation = prior
        XCTAssertEqual(idle.size, CGSize(width: 78, height: 30))
        XCTAssertEqual(idle.radius, 15)
        XCTAssertEqual(after.geometry.menuHeight, idle.size.height)

        let comparison = HStack(spacing: 0) {
            sample(before, pose: prior, label: "调整前")
            sample(after, pose: idle, label: "调整后")
        }
        .overlay { Rectangle().fill(.white.opacity(0.6)).frame(width: 1) }
        .environment(\.displayScale, 2)
        let renderer = ImageRenderer(content: comparison)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)

        // Measure the real silhouettes at the menu bar's midline.
        let strip = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: 60)))
        let bar = NSBitmapImageRep(cgImage: strip)
        for (side, width) in [144, 156].enumerated() {
            let center = image.width / 4 + side * image.width / 2
            let dark = ((center - 100)..<(center + 100)).filter { x in
                (bar.colorAt(x: x, y: 30)?.usingColorSpace(.deviceRGB)?.redComponent ?? 1) < 0.1
            }
            XCTAssertEqual(dark, Array((center - width / 2)..<(center + width / 2)))
        }

        if let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
            let dir = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            try XCTUnwrap(png).write(to: dir.appendingPathComponent("IslandIdleComparison.png"))
        }
    }

    @MainActor private func sample(_ state: ShelfState, pose: ShelfPose, label: String) -> some View {
        VStack(spacing: 0) {
            TopShelfView(state: state, tray: state.tray, show: { _ in }, command: { _ in },
                         copy: { _ in }, interactive: false)
                .padding(.top, (state.geometry.menuHeight - pose.size.height) / 2)
                .frame(width: 232, height: state.geometry.menuHeight, alignment: .top)
                .background(Color(red: 0.45, green: 0.51, blue: 0.61))
            HStack(spacing: 10) {
                Text(verbatim: label).fontWeight(.medium)
                Text(verbatim: "\(Int(pose.size.width)) × \(Int(pose.size.height))").monospacedDigit()
            }
            .font(.system(size: 14))
            .foregroundStyle(Color(red: 0.17, green: 0.22, blue: 0.31))
            .frame(width: 232, height: 46)
            .background(Color(red: 0.86, green: 0.90, blue: 0.93))
        }
    }
}
