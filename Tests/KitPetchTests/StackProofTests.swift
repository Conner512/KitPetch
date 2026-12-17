import AppKit
import SwiftUI
import XCTest
@testable import KitPetch

/// Two crops of a 560 pt desktop. The production view and layout determine
/// the thumbnails, hit-target placement, z-order and overflow count.
final class StackProofTests: XCTestCase {
    @MainActor func testRenderStackProof() async throws {
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set KITPETCH_LAYOUT_DIR to export the screenshot stacks.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared

        func sample<Content: View>(_ view: Content, _ w: CGFloat, _ h: CGFloat) throws -> NSImage {
            let renderer = ImageRenderer(content: view.frame(width: w, height: h).environment(\.colorScheme, .light))
            renderer.scale = 2
            return try XCTUnwrap(renderer.nsImage)
        }
        let lake = try sample(ProofLake(sunset: false), 420, 300)
        let sunset = try sample(ProofLake(sunset: true), 350, 250)
        let dawn = try sample(ProofLake(sunset: false).scaleEffect(x: -1, y: 1).hueRotation(.degrees(-23)), 392, 280)
        let list = try sample(ProofList(), 308, 220)
        let chart = try sample(ProofChart(), 336, 240)
        let week = DesignFixture.schedule()
        let left = [chart, list, lake]
        let right = [dawn, week, sunset, list, chart, lake, week, chart]
        let desktop = CGRect(x: 0, y: 0, width: 246, height: 560)
        let overflow = CapturePreviewLayout.placements(count: right.count, in: desktop, onLeft: false)
        XCTAssertTrue(overflow.contains { $0.stackCount > 1 && $0.depth == 0 })
        let proof = HStack(spacing: 14) {
            column("连续截图", images: left, desktop: desktop)
            column("自动叠放", images: right, desktop: desktop)
        }
        .padding(.horizontal, 14).padding(.bottom, 12)
        .background {
            LinearGradient(colors: [Color(red: 0.80, green: 0.91, blue: 1), Color(red: 0.93, green: 0.93, blue: 1),
                                    Color(red: 0.80, green: 0.79, blue: 0.99)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .environment(\.controlActiveState, .key)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: proof)
        renderer.scale = 2
        let cg = try XCTUnwrap(renderer.cgImage)
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent("StackProof.png"), options: .atomic)
    }

    @MainActor private func column(_ title: String, images: [NSImage], desktop: CGRect) -> some View {
        let slots = CapturePreviewLayout.placements(count: images.count, in: desktop, onLeft: false)
        return VStack(spacing: 0) {
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Color(red: 0.11, green: 0.17, blue: 0.32))
                .offset(y: 16).frame(height: 34)
            ZStack(alignment: .topLeading) {
                ForEach(Array(slots.indices.reversed()), id: \.self) { index in
                    let item = slots[index]
                    let rect = item.frame
                    CaptureCard(image: images[index], copyStatus: .recorded,
                                hovered: item.depth == 0 && item.stackCount > 1, stackCount: item.stackCount,
                                action: { _ in }, dismiss: {})
                        .frame(width: rect.width, height: rect.height)
                        .shadow(color: Color.indigo.opacity(0.17), radius: 8, y: 4)
                        .position(x: rect.midX, y: desktop.height - rect.midY)
                }
            }.frame(width: desktop.width, height: desktop.height)
        }
    }
}

// All material in the proof is drawn locally. No actual desktop or clipboard data.
private struct ProofLake: View {
    let sunset: Bool

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { .init(x: x * w, y: y * h) }
            let sky: [Color] = sunset ? [.indigo, .pink.opacity(0.7), .orange.opacity(0.8)] :
                [Color(red: 0.18, green: 0.53, blue: 1), Color.cyan.opacity(0.7), .white]
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                Gradient(colors: sky), startPoint: .zero, endPoint: point(0, 0.66)))
            let diameter = h * 0.23
            context.fill(Path(ellipseIn: CGRect(origin: point(sunset ? 0.44 : 0.59, 0.23),
                                                 size: CGSize(width: diameter, height: diameter))),
                         with: .color(Color(red: 1, green: 0.95, blue: 0.81)))
            let base = sunset ? Color.indigo : Color(red: 0.05, green: 0.44, blue: 0.70)
            for layer in 0..<3 {
                let y = 0.36 + CGFloat(layer) * 0.11
                var ridge = Path()
                ridge.move(to: point(0, y))
                ridge.addCurve(to: point(1, y - 0.08), control1: point(0.4, y - 0.35), control2: point(0.5, y + 0.59))
                ridge.addLine(to: point(1, 1))
                ridge.addLine(to: point(0, 1))
                ridge.closeSubpath()
                context.fill(ridge, with: .color(base.opacity(0.30 + 0.21 * Double(layer))))
            }
            context.fill(Path(CGRect(origin: point(0, 0.71), size: size)), with: .linearGradient(
                Gradient(colors: [Color.white.opacity(0.75), base]), startPoint: point(0, 0.71), endPoint: point(0, 1)))
            for layer in 0..<2 {
                var coast = Path()
                coast.move(to: point(0, 0.70))
                coast.addQuadCurve(to: point(0.76, 1), control: point(0.21, 0.91))
                coast.addLine(to: point(0, 1))
                coast.closeSubpath()
                if layer == 1 { coast = coast.applying(.init(a: -0.65, b: 0, c: 0, d: 1, tx: w, ty: 0.09 * h)) }
                context.fill(coast, with: .color(Color(red: 0.04, green: 0.17, blue: 0.37).opacity(0.73)))
            }
        }.background(.white)
    }
}

private struct ProofList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("会议备忘").font(.system(size: 24, weight: .bold))
            ForEach(["核对交付清单", "整理联调记录", "确认下周安排"], id: \.self) { item in
                HStack(spacing: 10) {
                    Image(systemName: item == "确认下周安排" ? "circle" : "checkmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text(item)
                }.font(.system(size: 18))
            }
        }.padding(.leading, 28).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Color(red: 1, green: 0.99, blue: 0.95))
    }
}

private struct ProofChart: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("本周流量").font(.system(size: 22, weight: .semibold))
            HStack(alignment: .bottom, spacing: 14) {
                ForEach([46, 70, 51, 84, 72, 102, 94], id: \.self) { value in
                    RoundedRectangle(cornerRadius: 6).fill(value == 102 ? .blue : .blue.opacity(0.24))
                        .frame(height: CGFloat(value))
                }
            }
            HStack(spacing: 14) {
                ForEach(Array("一二三四五六日"), id: \.self) { day in
                    Text(String(day)).frame(maxWidth: .infinity)
                }
            }.font(.system(size: 15)).foregroundStyle(.secondary)
        }.padding(26).frame(maxWidth: .infinity, maxHeight: .infinity).background(.white)
    }
}
