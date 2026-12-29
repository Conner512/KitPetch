import SwiftUI
import AppKit

enum CapturePhase { case selecting, starting, running, paused, saving }

@MainActor
final class CaptureProgress: ObservableObject {
    let tool: CaptureTool
    @Published var phase = CapturePhase.selecting
    @Published private(set) var format: RecordingFormat
    @Published var elapsed = 0
    @Published var scrollSize = ""
    @Published var hint = "正在准备首屏…"
    @Published var scrollBlocked = false
    @Published var automaticScroll = false
    @Published var scrollThumbnail: CGImage?
    var canSwitchToManual: Bool { scrollBlocked || (automaticScroll && !scrollSize.isEmpty) }
    var retryScroll: (() -> Void)?
    var manualScroll: (() -> Void)?

    enum Recovery { case retry, manual }

    func recoverScroll(_ choice: Recovery) {
        guard tool == .scroll, phase == .running,
              choice == .manual ? canSwitchToManual : scrollBlocked else { return }
        guard let action = choice == .retry ? retryScroll : manualScroll else { return }
        if choice == .manual { automaticScroll = false }
        scrollBlocked = false
        action()
    }

    init(tool: CaptureTool, video: RecordingFormat) {
        self.tool = tool
        format = video
    }

    func selectFormat(_ value: RecordingFormat) {
        guard tool == .video, phase == .selecting, format != value else { return }
        format = value
    }

    static func clock(_ seconds: Int) -> String {
        String(format: "%02d:%02d", max(0, seconds) / 60, max(0, seconds) % 60)
    }

    var menuTitle: String {
        switch phase {
        case .selecting: return "取消\(tool.title)"
        case .starting: return "取消启动录制"
        case .running, .paused: return tool == .scroll ? "完成滚动截图" : "结束录制"
        case .saving: return tool == .scroll ? "正在拼接…" : "正在生成预览…"
        }
    }
}

struct CaptureStrip {
    let state: CaptureProgress
    let togglePause: () -> Void
    let end: () -> Void
    let discard: () -> Void
}

struct ScrollControlStrip: View {
    @ObservedObject var state: CaptureProgress
    let end: () -> Void
    let discard: () -> Void
    var width: CGFloat = CaptureHUD.size.width
    var labels = CaptureLabels()
    private var active: Bool { state.phase == .running }
    private var narrow: Bool { width < 530 }

    var body: some View {
        Group {
            if narrow {
                VStack(spacing: 6) {
                    status
                    if active { actions }
                }
            } else {
                HStack(spacing: 12) {
                    status
                    if active { actions }
                }
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, narrow ? 12 : 18)
        .frame(width: width, height: CaptureHUD.height(for: width))
        .background(KPGlass(radius: narrow ? 24 : 32))
        .environment(\.controlActiveState, .key)
    }

    private var status: some View {
        HStack(spacing: 12) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 22, height: 32).help(labels("drag"))
            if active {
                Image(systemName: state.scrollBlocked ? "exclamationmark.triangle" : state.tool.icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(state.scrollBlocked ? Color.orange : Color.primary)
                    .frame(width: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(labels(state.hint)).fontWeight(.semibold).lineLimit(2)
                    if !state.scrollSize.isEmpty {
                        Text(state.scrollSize).monospacedDigit().font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }.layoutPriority(1)
                Spacer(minLength: 0)
                if !narrow, !state.scrollBlocked, width >= 590, let preview = state.scrollThumbnail {
                    // Show the latest part of the growing document in the bar.
                    // The separate pass-through preview preserves the full height.
                    Image(decorative: preview, scale: 1).resizable().scaledToFill()
                        .frame(width: 102, height: 34, alignment: .bottom)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.15)))
                        .accessibilityHidden(true)
                }
            } else {
                ProgressView().controlSize(.small)
                Text(labels("stitching"))
                Spacer()
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if state.scrollBlocked {
                action(labels("retry")) { state.recoverScroll(.retry) }
                    .help(labels("retryHint"))
            }
            if state.scrollBlocked || state.automaticScroll {
                action(labels("switch")) { state.recoverScroll(.manual) }
                    .disabled(!state.canSwitchToManual)
                    .help(labels("switchHint"))
            }
            action(labels("done"), primary: true, end)
            Divider().frame(height: 22).padding(.horizontal, 2)
            Button(action: discard) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).help(labels("discard")).accessibilityLabel(labels("discard"))
        }
    }

    private func action(_ title: String, primary: Bool = false, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title).fontWeight(primary ? .semibold : .medium)
                .lineLimit(1).foregroundStyle(primary ? Color.white : Color.primary)
                .frame(width: narrow ? min(72, floor((width - 90) / 3)) : 84, height: 34)
                .background(primary ? Color(nsColor: .systemBlue) : Color.primary.opacity(0.08), in: Capsule())
                .contentShape(Capsule())
        }.buttonStyle(.plain).fixedSize()
    }
}

private final class ControlHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
}

/// These windows cover the *physical* display, including the menu bar.
/// AppKit normally constrains a panel below it when ordering the panel in.
/// Moving just the top strip creates a dark band across the selected pixels.
class CaptureOverlayPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
final class CaptureHUD {
    nonisolated static let size = CGSize(width: 620, height: 66)
    nonisolated static func height(for width: CGFloat) -> CGFloat { width < 530 ? 102 : size.height }
    private var windows = [NSPanel]()
    private(set) var recording: RecordingHUD?

    nonisolated static func frame(around selection: CGRect, visible: CGRect) -> CGRect {
        let width = min(size.width, visible.width - 16)
        return CaptureBarPlacement.frame(size: CGSize(width: width, height: height(for: width)),
                                         around: selection, visible: visible, gap: 10)
    }

    // A single transparent rectangle still covers the hit-test point in
    // some WindowServer snapshots. Keep the guide's interior window-free.
    nonisolated static func scrollEdges(around area: CGRect) -> [CGRect] {
        let d = ScrollOutline.margin
        return ScrollOutline.outside(area, in: area.insetBy(dx: -d, dy: -d))
    }

    func maskPanels(around selection: CGRect, on displays: [CGRect]) -> [NSPanel] {
        displays.flatMap { ScrollOutline.outside(selection, in: $0) }.map { rect in
            let mask = passivePanel(rect)
            // Keep the live preview (statusBar - 1) and controls above the veil.
            mask.level = .init(rawValue: NSWindow.Level.statusBar.rawValue - 2)
            mask.backgroundColor = ScrollOutline.veil
            return mask
        }
    }

    private func passivePanel(_ rect: CGRect) -> NSPanel {
        let window = panel(rect, passive: true)
        window.isMovable = false
        window.setFrame(rect, display: false)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isExcludedFromWindowsMenu = true
        window.setAccessibilityElement(false)
        return window
    }

    // Recording status lives in the toolbar. Keep the same unobtrusive guide
    // during scrolling, recording and pause, leaving the center window-free.
    func outlinePanels(around selection: CGRect, on display: CGRect, scale: CGFloat) -> [NSPanel] {
        let guide = ScrollOutline.guide(around: selection, on: display)
        return Self.scrollEdges(around: guide).map { rect in
            let edge = passivePanel(rect)
            edge.contentView = ScrollEdgeView(edge: rect, guide: guide, scale: scale)
            return edge
        }
    }

    // Install these before the picker orders out. The same windows stay up
    // through permission checks, pause/retry and saving until close().
    func takeOverSelection(_ region: CaptureRegion) {
        let selection = region.screenRect
        windows = maskPanels(around: selection, on: NSScreen.screens.map(\.frame))
        windows += outlinePanels(around: selection, on: region.screen.frame, scale: region.screen.backingScaleFactor)
        showPanels()
    }

    // The picker (including its field editor) has closed. All remaining
    // windows are nonactivating, borderless and transparent to mouse input.
    func showCountdown(_ label: NSTextField, around selection: CGRect, visible: CGRect) {
        windows = maskPanels(around: selection, on: NSScreen.screens.map(\.frame))
        windows.append(countdownPanel(label, around: selection, visible: visible))
        showPanels()
    }

    func countdownPanel(_ label: NSTextField, around selection: CGRect, visible: CGRect) -> NSPanel {
        let safe = visible.insetBy(dx: 8, dy: 8)
        let size = CGSize(width: min(safe.width, ceil(label.fittingSize.width) + 32), height: 34)
        let x = min(safe.maxX - size.width, max(safe.minX, selection.midX - size.width / 2))
        let y = min(safe.maxY - size.height, max(safe.minY, selection.midY - size.height / 2))
        let positions = [CGPoint(x: x, y: selection.minY - size.height - 12),
                         CGPoint(x: x, y: selection.maxY + 12),
                         CGPoint(x: selection.maxX + 12, y: y),
                         CGPoint(x: selection.minX - size.width - 12, y: y)]
        let origin = positions.first { safe.contains(CGRect(origin: $0, size: size)) }
            ?? CGPoint(x: x, y: safe.maxY - size.height)
        let panel = passivePanel(CGRect(origin: CGPoint(x: origin.x.rounded(), y: origin.y.rounded()), size: size))
        let badge = NSView(frame: CGRect(origin: .zero, size: size))
        badge.wantsLayer = true
        badge.layer?.cornerRadius = size.height / 2
        badge.layer?.backgroundColor = NSColor(white: 0.10, alpha: 0.89).cgColor
        let height = label.fittingSize.height
        label.frame = CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
        badge.addSubview(label)
        panel.contentView = badge
        return panel
    }

    private func showPanels() {
        for panel in windows {
            let target = panel.frame
            panel.orderFrontRegardless()
            // The first order can attach the panel to another screen or
            // Space. Restore physical display coordinates after that handoff.
            if panel.frame != target { panel.setFrame(target, display: true) }
        }
    }

    func present(_ region: CaptureRegion, strip: CaptureStrip, placement: RecordingPlacement = .automatic) {
        if region.action == .startRecording {
            // All live panels are created after the process exclusion filter.
            // Only the ink drawing is composited back into the output.
            recording = RecordingHUD(screen: region.screen, selection: region.screenRect,
                                     strip: strip, placement: placement)
            return
        }
        let frame = Self.frame(around: region.screenRect, visible: region.screen.visibleFrame)
        let controls = controlPanel(frame)
        let row = ScrollControlStrip(state: strip.state, end: strip.end, discard: strip.discard, width: frame.width)
        let host = ControlHost(rootView: row)
        host.sizingOptions = []
        controls.contentView = host
        controls.setFrame(frame, display: false)
        windows.append(controls)
        controls.orderFrontRegardless()
    }

    private func controlPanel(_ frame: CGRect) -> NSPanel {
        let controls = panel(frame)
        controls.isFloatingPanel = true
        controls.hidesOnDeactivate = false
        controls.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        controls.isExcludedFromWindowsMenu = true
        // Keep spaces between glyphs opaque to WindowServer hit-testing.
        controls.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.02)
        controls.ignoresMouseEvents = false
        controls.isMovableByWindowBackground = true
        controls.hasShadow = true
        return controls
    }

    func recordingPanel(_ toolbar: RecordingToolbar, visible: CGRect) -> NSPanel {
        var frame = toolbar.position
        // Preserve the picker location while keeping every button reachable
        // if the usable area changed as recording began.
        frame.origin.x = max(visible.minX, min(visible.maxX - frame.width, frame.minX))
        frame.origin.y = max(visible.minY, min(visible.maxY - frame.height, frame.minY))
        let controls = controlPanel(frame)

        // Keep the panel root separate from the picker. The transferred view
        // used screen-relative coordinates before becoming a local child.
        let host = NSView(frame: CGRect(origin: .zero, size: frame.size))
        controls.contentView = host
        controls.setFrame(frame, display: false)
        toolbar.frame = host.bounds
        toolbar.autoresizingMask = [.width, .height]
        toolbar.isHidden = false
        host.addSubview(toolbar)
        host.layoutSubtreeIfNeeded()
        return controls
    }

    private func panel(_ rect: CGRect, passive: Bool = false) -> NSPanel {
        let type: NSPanel.Type = passive ? CaptureOverlayPanel.self : NSPanel.self
        let window = type.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        window.backgroundColor = .clear
        window.worksWhenModal = true
        window.isOpaque = false
        window.level = .statusBar
        window.hidesOnDeactivate = false
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        return window
    }

    func setHidden(_ hidden: Bool) {
        recording?.setHidden(hidden)
        for window in windows {
            if hidden { window.orderOut(nil) }
            else { window.orderFrontRegardless() }
        }
    }

    func close() {
        recording?.close()
        recording = nil
        for window in windows { window.orderOut(nil); window.close() }
        windows.removeAll()
    }
}
