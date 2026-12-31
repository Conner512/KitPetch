import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import KitPetch

@MainActor
final class FogToolbarTests: XCTestCase {
    func testFiveStableShortNamesAndFullHints() {
        let tools = CaptureTool.allCases
        let zh = CaptureLabels(language: "zh-Hans"), en = CaptureLabels(language: "en")
        XCTAssertEqual(tools.map { zh($0.rawValue) }, ["区域", "窗口", "全屏", "滚动", "录制"])
        XCTAssertEqual(tools.map { en($0.rawValue) }, ["Area", "Window", "Screen", "Scroll", "Record"])
        XCTAssertTrue(zh.tip(.video, number: 5).contains("屏幕录制 · 先选范围"))
        XCTAssertTrue(en.tip(.video, number: 5).contains("Choose a region first"))
        for labels in [zh, en] {
            for (index, tool) in tools.enumerated() {
                let tip = labels.tip(tool, number: index + 1)
                XCTAssertTrue(tip.contains(labels.title(tool)))
                XCTAssertTrue(tip.hasSuffix(String(index + 1)))
            }
        }
    }

    func testHintsFitVisibleDisplayAndNeverOverlapButtons() throws {
        for width: CGFloat in [320, 360, 480, 489, 546, 620, 642, 860, 1280, 1728] {
            for origin: CGFloat in [-1728, 0, 1512] {
                let visible = CGRect(x: origin, y: -244, width: width, height: 540)
                let layout = PaletteLayout(in: visible)
                XCTAssertTrue(visible.contains(layout.frame))
                for index in 0..<5 {
                    let rect = try XCTUnwrap(layout.hintFrame(index: index, size: CGSize(width: 270, height: 30),
                                                              visible: visible))
                    XCTAssertTrue(visible.contains(rect))
                    XCTAssertFalse(rect.intersects(layout.frame))
                }
            }
        }
    }

    func testFarSidePlacementWithTopAndBottomBlocked() {
        for x: CGFloat in [-1670, 0, 1440] {
            let visible = CGRect(x: x, y: -200, width: 1440, height: 790)
            for left in [true, false] {
                let target = CGRect(x: left ? x : x + 780, y: -194, width: 660, height: 774)
                for frame in [CaptureHUD.frame(around: target, visible: visible),
                              CaptureBarPlacement.frame(size: CGSize(width: 548, height: 66),
                                                        around: target, visible: visible, gap: 16)] {
                    XCTAssertTrue(visible.insetBy(dx: 8, dy: 8).contains(frame))
                    XCTAssertFalse(target.intersects(frame))
                }
            }
        }
    }

    func testPickerStacksAndControlsFitBeforeAndAfterSelection() throws {
        _ = NSApplication.shared
        for language in ["zh-Hans", "en"] {
            let labels = CaptureLabels(language: language)
            for width: CGFloat in [320, 360, 480, 534, 546, 620, 642, 860, 1280, 1728] {
                let bounds = CGRect(x: 0, y: 0, width: width, height: 552)
                for tool: CaptureTool in [.area, .scroll, .video] {
                    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    let picker = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2,
                                                     state: CaptureProgress(tool: tool, video: .gif), labels: labels)
                    window.contentView = picker
                    let bar = picker.bar
                    for selected in [false, true] {
                        if selected { picker.setSelection(bounds) }
                        picker.layoutSubtreeIfNeeded()
                        XCTAssertTrue(bounds.contains(bar.frame))
                        let rowHost = picker.recordingToolbar?.content ?? bar
                        let rows = rowHost.subviews.compactMap { $0 as? NSStackView }
                        let key = "\(language) \(width) \(tool) selected=\(selected)"
                        XCTAssertEqual(rows.count, tool == .video ? 3 : 2)
                        for (i, row) in rows.enumerated() {
                            XCTAssertTrue(rowHost.bounds.contains(row.frame), "\(key) \(row.frame) \(rowHost.bounds)")
                            for next in rows.dropFirst(i + 1) {
                                XCTAssertFalse(row.frame.intersects(next.frame), "\(key) \(row.frame) \(next.frame)")
                            }
                        }
                    }
                }
            }
        }
    }

    func testRecordingActionSizesHitAreasAndSelectionStates() throws {
        _ = NSApplication.shared
        for (language, appearance) in [("zh-Hans", NSAppearance.Name.aqua), ("en", .darkAqua)] {
            let labels = CaptureLabels(language: language)
            for width: CGFloat in [320, 641, 642, 1280] {
                let frame = CGRect(x: 0, y: 0, width: width, height: 552)
                let panel = RegionPanel(displayFrame: frame, screen: nil)
                defer { panel.close() }
                panel.appearance = NSAppearance(named: appearance)
                let state = CaptureProgress(tool: .video, video: .mp4)
                let view = RegionSelectionView(size: frame.size, visible: frame, scale: 2, state: state, labels: labels)
                panel.contentView = view
                let bar = try XCTUnwrap(view.recordingToolbar)
                let buttons = bar.content.actions.arrangedSubviews.compactMap { $0 as? NSButton }
                XCTAssertEqual(buttons.map(\.title), [labels("cancel"), labels("start")])
                let cancel = try XCTUnwrap(buttons.first), start = try XCTUnwrap(buttons.last)
                var cancelled = 0, started: [CGRect] = []
                view.onCancel = { cancelled += 1 }
                view.onConfirm = { rect, action in
                    XCTAssertEqual(action, .startRecording)
                    started.append(rect)
                }
                view.layoutSubtreeIfNeeded()
                XCTAssertFalse(start.isEnabled)
                XCTAssertTrue(cancel.isEnabled)
                XCTAssertEqual(start.bounds.size, cancel.bounds.size, "\(language) \(width)")
                XCTAssertEqual(start.bounds.size, CGSize(width: 72, height: 28))
                let size = start.bounds.size
                for (i, format) in RecordingFormat.allCases.enumerated() {
                    state.selectFormat(format)
                    let rect = i == 0 ? frame : frame.insetBy(dx: 48, dy: 110)
                    view.setSelection(rect)
                    view.layoutSubtreeIfNeeded()
                    XCTAssertFalse(bar.content.second.frame.intersects(bar.content.actions.frame))
                    XCTAssertEqual(start.frame.midY, cancel.frame.midY)
                    XCTAssertLessThan(cancel.frame.maxX, start.frame.minX)
                    for button in buttons {
                        XCTAssertTrue(button.isEnabled)
                        XCTAssertFalse(button.isBordered)
                        XCTAssertEqual(button.bounds.size, size)
                        XCTAssertEqual(button.layer?.cornerRadius, size.height / 2)
                        XCTAssertLessThan(button.attributedTitle.size().width, size.width)
                        let box = button.convert(button.bounds, to: view)
                        XCTAssertTrue(bar.frame.contains(box))
                        // Probe both sides of each edge from the selection surface.
                        func hits(_ x: CGFloat, _ y: CGFloat) -> Bool {
                            guard let hit = view.hitTest(CGPoint(x: x, y: y)) else { return false }
                            return hit === button || hit.isDescendant(of: button)
                        }
                        XCTAssertTrue(hits(box.midX, box.midY))
                        for offset: CGFloat in [1, -1] {
                            XCTAssertEqual(hits(box.minX + offset, box.midY), offset > 0)
                            XCTAssertEqual(hits(box.maxX - offset, box.midY), offset > 0)
                            XCTAssertEqual(hits(box.midX, box.minY + offset), offset > 0)
                            XCTAssertEqual(hits(box.midX, box.maxY - offset), offset > 0)
                        }
                    }
                    if i == 1, width == 320 || width == 1280,
                       let path = ProcessInfo.processInfo.environment["KITPETCH_LAYOUT_DIR"] {
                        let rep = try XCTUnwrap(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
                        bar.cacheDisplay(in: bar.bounds, to: rep)
                        let name = "RecordingActions-\(language)-\(Int(width)).png"
                        let file = URL(fileURLWithPath: path).appendingPathComponent(name)
                        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: file)
                    }
                    view.pressReturn()
                    XCTAssertTrue(started.isEmpty)
                    start.performClick(nil)
                    XCTAssertEqual(started, [rect])
                    XCTAssertEqual(state.format, format)
                    started.removeAll()
                    view.clear()
                    XCTAssertFalse(start.isEnabled)
                }
                cancel.performClick(nil)
                XCTAssertEqual(cancelled, 1)
                XCTAssertTrue(started.isEmpty)
            }
        }
    }

    func testEnglishRecordingRetainsGlassAndLiveButtonTargets() throws {
        _ = NSApplication.shared
        for width: CGFloat in [320, 642, 1280] {
            let bounds = CGRect(x: 0, y: 0, width: width, height: 580)
            let state = CaptureProgress(tool: .video, video: .gif)
            let picker = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2,
                                             state: state, labels: .init(language: "en"))
            picker.setSelection(bounds.insetBy(dx: 40, dy: 120))
            let bar = try XCTUnwrap(picker.recordingToolbar)
            let glass = try XCTUnwrap(bar.subviews.first)
            let material = try XCTUnwrap(glass.subviews.first)
            bar.transfer(to: .zero, pixels: .init(width: 560, height: 680))
            let panel = CaptureHUD().recordingPanel(bar, visible: bounds)
            defer { panel.close() }
            let host = try XCTUnwrap(panel.contentView)
            state.phase = .starting
            bar.bind(CaptureStrip(state: state, togglePause: {}, end: {}, discard: {}), animated: true)
            for (phase, titles) in [(CapturePhase.starting, ["Cancel"]), (.running, ["Pause", "Stop"]),
                                    (.paused, ["Resume", "Stop"]), (.saving, [])] {
                state.phase = phase
                host.layoutSubtreeIfNeeded()
                XCTAssertTrue(glass === bar.subviews.first)
                XCTAssertTrue(material === glass.subviews.first)
                let buttons = bar.content.actions.arrangedSubviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                XCTAssertEqual(buttons.map(\.title), titles)
                XCTAssertFalse(bar.content.second.frame.intersects(bar.content.actions.frame))
                for button in buttons {
                    let center = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
                    let hit = try XCTUnwrap(host.hitTest(button.convert(center, to: host.superview)))
                    XCTAssertTrue(hit === button || hit.isDescendant(of: button))
                }
            }
        }
    }

    func testSelectionBarWhitespaceCannotReplaceTheSelection() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 1024, height: 740)
        let area = bounds.insetBy(dx: 140, dy: 148)
        for tool: CaptureTool in [.area, .scroll, .video] {
            let panel = RegionPanel(displayFrame: bounds, screen: nil)
            defer { panel.close() }
            let picker = RegionSelectionView(size: bounds.size, visible: bounds, scale: 2,
                                             state: CaptureProgress(tool: tool, video: .gif))
            panel.contentView = picker
            picker.setSelection(area)
            var submitted: [CGRect] = []
            picker.onConfirm = { rect, _ in submitted.append(rect) }
            let bar = picker.bar.frame
            let point = CGPoint(x: bar.midX, y: bar.maxY - 3)
            let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            picker.mouseDown(with: down)
            XCTAssertTrue(picker.hasSelection)
            XCTAssertFalse(picker.bar.isHidden)
            XCTAssertTrue(submitted.isEmpty)
            picker.confirmSelection()
            XCTAssertEqual(submitted, [area])
        }
    }

    func testSyntheticPaletteFrames() throws {
        _ = NSApplication.shared
        guard let path = ProcessInfo.processInfo.environment["KITPETCH_TOOLBAR_PROOFS"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func render(_ state: PaletteSelection, dark: Bool, language: String) throws -> CGImage {
            let content = CapturePaletteStrip(selection: state, choose: { _ in }, labels: .init(language: language))
                .shadow(color: .black.opacity(dark ? 0.32 : 0.17), radius: 14, y: 7)
                .padding(.horizontal, 42).padding(.vertical, 46)
                .background {
                    LinearGradient(colors: dark
                        ? [Color(red: 0.07, green: 0.10, blue: 0.24), .indigo, .teal]
                        : [Color(red: 0.65, green: 0.85, blue: 1), Color(red: 0.78, green: 0.80, blue: 1),
                           Color(red: 0.98, green: 0.84, blue: 0.84)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                .environment(\.controlActiveState, .key)
                .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            return try XCTUnwrap(renderer.cgImage)
        }
        func write(_ image: CGImage, _ name: String) throws {
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
        }
        for dark in [false, true] {
            for language in ["zh-Hans", "en"] {
                let selection = PaletteSelection()
                selection.highlighted = dark ? .video : .scroll
                try write(render(selection, dark: dark, language: language), "Toolbar-\(language)-\(dark ? "Dark" : "Light")")
            }
        }
        let compact = PaletteSelection(columns: 3)
        compact.highlighted = .screen
        try write(render(compact, dark: false, language: "en"), "Toolbar-Compact")
        let state = PaletteSelection()
        let gif = directory.appendingPathComponent("Toolbar-Keyboard.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(gif as CFURL, UTType.gif.identifier as CFString, 6, nil))
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for i in 0..<6 {
            if i > 0 { XCTAssertTrue(state.handle(124, modifiers: []) { _ in XCTFail("Navigation selected a tool") }) }
            let frame = try render(state, dark: false, language: "zh-Hans")
            CGImageDestinationAddImage(destination, frame,
                [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.7]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let frames = try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(frames), 6)
    }
}
