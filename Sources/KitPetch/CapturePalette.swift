import AppKit
import Combine
import SwiftUI

/// A nonactivating panel keeps the frontmost application available for window
/// picking and scrolling. Only mouse clicks are observed outside this panel.
@MainActor
final class CapturePalette {
    private var panel: CapturePalettePanel?
    private var hintPanel: NSPanel?
    private var closedWindowIDs: Set<CGWindowID> = []
    private var closedAt = -TimeInterval.infinity
    // Protect the immediate handoff from stale ScreenCaptureKit snapshots
    // without retaining a reused window number on an unrelated future shot.
    var lastWindowIDs: Set<CGWindowID> {
        ProcessInfo.processInfo.systemUptime - closedAt <= 1 ? closedWindowIDs : []
    }
    private var completion: ((CaptureTool?) -> Void)?
    private var observers = Set<AnyCancellable>()
    var isVisible: Bool { panel?.isVisible == true }

    func present(on screen: NSScreen, select: @escaping (CaptureTool) -> Void, dismiss: @escaping () -> Void) {
        close()
        closedWindowIDs.removeAll()
        let layout = PaletteLayout(in: screen.visibleFrame)
        let frame = layout.frame
        let panel = CapturePalettePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false, screen: screen)
        self.panel = panel
        completion = { tool in
            if let tool { select(tool) } else { dismiss() }
        }
        let end: (CaptureTool?) -> Void = { [weak self, weak panel] tool in
            guard let self, let panel, self.panel === panel else { return }
            self.finish(tool)
        }
        let selection = PaletteSelection(columns: layout.columns)
        let view = CapturePaletteStrip(selection: selection, choose: end)
            .scaleEffect(layout.scale)
            .frame(width: frame.width, height: frame.height)
        let host = PaletteHost(rootView: view)
        host.sizingOptions = []
        panel.contentView = host
        panel.setFrame(frame, display: false)
        panel.title = ShortcutAction.allInOne.title
        panel.isOpaque = false
        // WindowServer can pass clicks between glyphs through a clear panel
        // before SwiftUI sees them. Keep a faint backing under the glass.
        panel.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.02)
        panel.isFloatingPanel = true
        panel.worksWhenModal = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isExcludedFromWindowsMenu = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.animationBehavior = .none
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.handleKey = { event in
            selection.handle(event.keyCode, modifiers: event.modifierFlags, choose: end)
        }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { _ in end(nil) }) {
            AnyCancellable { NSEvent.removeMonitor(global) }.store(in: &observers)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak panel] event in
            if event.window !== panel { end(nil) }
            return event
        }) {
            AnyCancellable { NSEvent.removeMonitor(local) }.store(in: &observers)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: panel)
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification),
                   workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification),
                   workspace.publisher(for: NSWorkspace.screensDidSleepNotification))
            .sink { _ in end(nil) }.store(in: &observers)
        let visible = screen.visibleFrame
        selection.$highlighted.removeDuplicates().sink { [weak self] tool in
            self?.showHint(tool, layout: layout, visible: visible)
        }.store(in: &observers)
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    // A passive, separate tip keeps the panel's entire clickable rectangle
    // backed and does not leave a system tooltip behind during handoff.
    private func showHint(_ tool: CaptureTool?, layout: PaletteLayout, visible: CGRect) {
        hintPanel?.orderOut(nil)
        guard let tool, let index = PaletteSelection.tools.firstIndex(of: tool) else { return }
        let label = NSTextField(labelWithString: CaptureLabels().tip(tool, number: index + 1))
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        let size = CGSize(width: ceil(label.fittingSize.width) + 24, height: 30)
        guard let frame = layout.hintFrame(index: index, size: size, visible: visible) else { return }
        let hint = hintPanel ?? CaptureOverlayPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                                   backing: .buffered, defer: false)
        hintPanel = hint
        hint.isOpaque = false
        hint.backgroundColor = .clear
        hint.isReleasedWhenClosed = false
        hint.isRestorable = false
        hint.isExcludedFromWindowsMenu = true
        hint.ignoresMouseEvents = true
        hint.hidesOnDeactivate = false
        hint.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        hint.level = .popUpMenu
        hint.animationBehavior = .none
        hint.setAccessibilityElement(false)
        let badge = NSView(frame: CGRect(origin: .zero, size: size))
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 15
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        badge.layer?.backgroundColor = NSColor(white: 0.10, alpha: opaque ? 1 : 0.93).cgColor
        let height = label.fittingSize.height
        label.frame = CGRect(x: 0, y: floor((size.height - height) / 2), width: size.width, height: height)
        badge.addSubview(label)
        hint.contentView = badge
        hint.setFrame(frame, display: false)
        hint.orderFrontRegardless()
    }

    func close() { finish(nil) }

    private func finish(_ tool: CaptureTool?) {
        guard let panel else { return }
        closedAt = ProcessInfo.processInfo.systemUptime
        closedWindowIDs = CaptureWindowID.collect([panel, hintPanel].compactMap { $0 }) { _ in true }
        let callback = completion
        completion = nil
        self.panel = nil
        observers.removeAll()
        hintPanel?.orderOut(nil)
        hintPanel?.close()
        hintPanel = nil
        panel.handleKey = nil
        panel.orderOut(nil)
        panel.close()
        callback?(tool)
    }
}

private final class CapturePalettePanel: CaptureOverlayPanel {
    override var canBecomeKey: Bool { true }
    var handleKey: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }
}

private final class PaletteHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class PaletteSelection: ObservableObject {
    static let tools = CaptureTool.allCases
    let columns: Int
    init(columns: Int = PaletteLayout.regularColumns) {
        self.columns = columns
    }
    @Published var highlighted: CaptureTool?
    @Published var hoveringClose = false

    func handle(_ code: UInt16, modifiers: NSEvent.ModifierFlags, choose: (CaptureTool?) -> Void) -> Bool {
        guard modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        let tools = Self.tools
        switch code {
        case 53: choose(nil)
        case 36, 76, 49: choose(highlighted ?? .area)
        case 125, 126:
            guard columns < tools.count else { return false }
            let current = highlighted.flatMap { tools.firstIndex(of: $0) } ?? 0
            let rowCount = (tools.count + columns - 1) / columns
            let nextRow = (current / columns + (code == 125 ? 1 : rowCount - 1)) % rowCount
            highlighted = tools[min(nextRow * columns + current % columns, tools.count - 1)]
        case 123, 124:
            let next = code == 124
            let current = highlighted.flatMap { tools.firstIndex(of: $0) } ?? (next ? -1 : 0)
            highlighted = tools[(current + (next ? 1 : -1) + tools.count) % tools.count]
        default:
            let row: [UInt16] = [18, 19, 20, 21, 23]
            let keypad: [UInt16] = [83, 84, 85, 86, 87]
            guard let index = row.firstIndex(of: code) ?? keypad.firstIndex(of: code),
                  tools.indices.contains(index) else { return false }
            choose(tools[index])
        }
        return true
    }
}

/// Keep the same tile size when the five tools wrap to 3 + 2. Measure the
/// tool and hint from the same layout so focus never drifts on a scaled panel.
struct PaletteLayout {
    static let regularColumns = CaptureTool.allCases.count
    static let tile = CGSize(width: 76, height: 68)
    static let spacing: CGFloat = 4
    static let firstColumn: CGFloat = 60
    static let inset: CGFloat = 9
    static let regularSize = size(columns: regularColumns)
    static let compactSize = size(columns: 3)
    let columns: Int
    let frame: CGRect
    let scale: CGFloat

    static func size(columns: Int) -> CGSize {
        let rows = (regularColumns + columns - 1) / columns
        return CGSize(width: firstColumn + CGFloat(columns) * (tile.width + spacing) - spacing + inset,
                      height: 2 * inset + CGFloat(rows) * (tile.height + spacing) - spacing)
    }

    init(in visible: CGRect) {
        let usableWidth = max(1, visible.width - 24)
        let usableHeight = max(1, visible.height - 24)
        func fit(_ size: CGSize) -> CGFloat {
            min(1, usableWidth / size.width, usableHeight / size.height)
        }
        let compact = fit(Self.compactSize) > fit(Self.regularSize)
        columns = compact ? 3 : Self.regularColumns
        let size = compact ? Self.compactSize : Self.regularSize
        let width = max(1, floor(size.width * fit(size)))
        scale = width / size.width
        let height = ceil(size.height * scale)
        let margin = min(52, (visible.height - height) / 2)
        frame = CGRect(x: floor(visible.midX - width / 2), y: visible.minY + floor(margin),
                       width: width, height: height)
    }

    func hintFrame(index: Int, size: CGSize, visible: CGRect) -> CGRect? {
        let column = CGFloat(index % columns)
        let center = Self.firstColumn + column * (Self.tile.width + Self.spacing) + Self.tile.width / 2
        let x = frame.minX + center * scale - size.width / 2
        let left = min(visible.maxX - size.width - 6, max(visible.minX + 6, x.rounded()))
        for y in [frame.maxY + 8, frame.minY - 8 - size.height] {
            let rect = CGRect(origin: CGPoint(x: left, y: y), size: size)
            if visible.contains(rect) { return rect }
        }
        return nil
    }
}

struct CapturePaletteStrip: View {
    @ObservedObject var selection: PaletteSelection
    let choose: (CaptureTool?) -> Void
    var labels = CaptureLabels()
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.accessibilityReduceTransparency) private var solid

    static func frame(in visible: CGRect) -> CGRect { PaletteLayout(in: visible).frame }

    var body: some View {
        let columns = selection.columns
        let size = PaletteLayout.size(columns: columns)
        let tools = PaletteSelection.tools
        let glass = RoundedRectangle(cornerRadius: 26, style: .continuous)
        HStack(spacing: 0) {
            Button { choose(nil) } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(.primary.opacity(selection.hoveringClose ? 0.18 : 0.075), in: Circle())
                    .frame(width: 48, height: 56).contentShape(Rectangle())
            }
            .accessibilityLabel(labels("close")).help(labels("close") + " (Esc)")
            .onHover { selection.hoveringClose = $0 }
            .padding(.leading, 1)
            Rectangle().fill(.primary.opacity(contrast == .increased ? 0.55 : 0.15))
                .frame(width: 1, height: size.height - 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: PaletteLayout.spacing) {
                ForEach(0..<((tools.count + columns - 1) / columns), id: \.self) { row in
                    let start = row * columns
                    HStack(spacing: PaletteLayout.spacing) {
                        ForEach(start..<min(start + columns, tools.count), id: \.self) { index in
                            tile(tools[index], number: index + 1)
                        }
                    }
                }
            }
            .padding(.leading, PaletteLayout.firstColumn - 50)
            .padding(.trailing, PaletteLayout.inset)
        }
        .buttonStyle(.plain)
        .frame(width: size.width, height: size.height)
        .background {
            KPGlass(radius: 26)
            if !solid && contrast != .increased {
                glass.fill((scheme == .dark ? Color(white: 0.12) : .white).opacity(0.35))
                glass.strokeBorder(.white.opacity(scheme == .dark ? 0.18 : 0.65), lineWidth: 0.8)
            }
        }
        .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: selection.highlighted)
        .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: selection.hoveringClose)
    }

    private func tile(_ tool: CaptureTool, number: Int) -> some View {
        let selected = selection.highlighted == tool
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        let active = scheme == .dark ? Color(red: 0.60, green: 0.83, blue: 1) : Color(red: 0, green: 0.33, blue: 0.70)
        let strong = differentiate || contrast == .increased
        return Button { choose(tool) } label: {
            VStack(spacing: 4) {
                Image(systemName: tool.icon).font(.system(size: 20, weight: .medium))
                    .symbolRenderingMode(.monochrome).frame(height: 26)
                Text(labels(tool.rawValue)).font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1).minimumScaleFactor(0.86)
            }
            .padding(.top, 4)
            .frame(width: PaletteLayout.tile.width, height: PaletteLayout.tile.height)
            .overlay(alignment: .topTrailing) {
                Text("\(number)").font(.system(size: 10, weight: .medium)).monospacedDigit()
                    .opacity(contrast == .increased ? 1 : 0.74)
                    .padding(.trailing, 8).padding(.top, 6)
            }
            .foregroundStyle(selected && contrast != .increased ? active : Color.primary)
            .background {
                if selected { shape.fill(.white.opacity(scheme == .dark ? 0.14 : 0.72)) }
            }
            .overlay {
                if selected {
                    shape.strokeBorder(strong ? Color.primary : active.opacity(0.44), lineWidth: strong ? 1.8 : 1)
                }
            }
            .contentShape(Rectangle())
        }
        .onHover { inside in
            if inside { selection.highlighted = tool }
            else if selection.highlighted == tool { selection.highlighted = nil }
        }
        .accessibilityLabel(labels.title(tool))
        .accessibilityHint(labels.tip(tool, number: number))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
