import AppKit
import Combine
import SwiftUI

/// A nonactivating panel keeps the frontmost application available for window
/// picking and scrolling. Only mouse clicks are observed outside this panel.
@MainActor
final class CapturePalette {
    private var panel: CapturePalettePanel?
    private var completion: ((CaptureTool?) -> Void)?
    private var observers = Set<AnyCancellable>()
    var isVisible: Bool { panel?.isVisible == true }

    func present(on screen: NSScreen, select: @escaping (CaptureTool) -> Void, dismiss: @escaping () -> Void) {
        close()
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
            .background { KPGlass(radius: 29) }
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
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func close() { finish(nil) }

    private func finish(_ tool: CaptureTool?) {
        guard let panel else { return }
        let callback = completion
        completion = nil
        self.panel = nil
        observers.removeAll()
        panel.handleKey = nil
        panel.orderOut(nil)
        panel.close()
        callback?(tool)
    }
}

private final class CapturePalettePanel: NSPanel {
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

/// Use a second row before scaling down the controls on a narrow display.
struct PaletteLayout {
    static let regularColumns = CaptureTool.allCases.count
    static let regularSize = CGSize(width: 530, height: 98)
    static let compactSize = CGSize(width: 354, height: 180)
    let columns: Int
    let frame: CGRect
    let scale: CGFloat

    init(in visible: CGRect) {
        let usableWidth = max(1, visible.width - 24)
        let usableHeight = max(1, visible.height - 24)
        func fit(_ size: CGSize) -> CGFloat {
            min(1, usableWidth / size.width, usableHeight / size.height)
        }
        let compact = fit(Self.compactSize) > fit(Self.regularSize)
        columns = compact ? (Self.regularColumns + 1) / 2 : Self.regularColumns
        let size = compact ? Self.compactSize : Self.regularSize
        let width = max(1, floor(size.width * fit(size)))
        scale = width / size.width
        let height = ceil(size.height * scale)
        let margin = min(52, (visible.height - height) / 2)
        frame = CGRect(x: floor(visible.midX - width / 2), y: visible.minY + floor(margin),
                       width: width, height: height)
    }
}

struct CapturePaletteStrip: View {
    @ObservedObject var selection: PaletteSelection
    let choose: (CaptureTool?) -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    static func frame(in visible: CGRect) -> CGRect { PaletteLayout(in: visible).frame }

    var body: some View {
        let columns = selection.columns
        let size = columns == PaletteLayout.regularColumns ? PaletteLayout.regularSize : PaletteLayout.compactSize
        let tools = PaletteSelection.tools
        HStack(spacing: 0) {
            Button { choose(nil) } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .background(.primary.opacity(selection.hoveringClose ? 0.18 : 0.075), in: Circle())
                    .frame(width: 46, height: 62).contentShape(Rectangle())
            }
            .accessibilityLabel("关闭").help("关闭 (Esc)")
            .onHover { selection.hoveringClose = $0 }
            Rectangle().fill(.primary.opacity(contrast == .increased ? 0.55 : 0.16))
                .frame(width: 1, height: size.height - 36)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                ForEach(0..<((tools.count + columns - 1) / columns), id: \.self) { row in
                    let start = row * columns
                    HStack(spacing: 6) {
                        ForEach(start..<min(start + columns, tools.count), id: \.self) { index in
                            tile(tools[index], number: index + 1)
                        }
                    }
                }
            }.padding(.horizontal, 11)
        }
        .padding(.leading, 3)
        .buttonStyle(.plain)
        .frame(width: size.width, height: size.height)
    }

    private func tile(_ tool: CaptureTool, number: Int) -> some View {
        let selected = selection.highlighted == tool
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let active = KP.color(0x005DC5, 0x93D1FF)
        let outline = selected && (differentiate || contrast == .increased)
        return Button { choose(tool) } label: {
            VStack(spacing: 6) {
                Image(systemName: tool.icon).font(.system(size: 21, weight: .medium))
                    .symbolRenderingMode(.monochrome).frame(height: 27)
                Text(tool.title).font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1).minimumScaleFactor(0.86)
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, minHeight: 76, maxHeight: 76)
            .overlay(alignment: .topTrailing) {
                Text("\(number)").font(.system(size: 10, weight: .medium)).monospacedDigit()
                    .opacity(contrast == .increased ? 1 : 0.74)
                    .padding(.trailing, 9).padding(.top, 7)
            }
            .foregroundStyle(selected && contrast != .increased ? active : Color.primary)
            .background { if selected { shape.fill(.white.opacity(scheme == .dark ? 0.15 : 0.72)) } }
            .overlay { if outline { shape.strokeBorder(.primary, lineWidth: 1.5) } }
            .contentShape(Rectangle())
        }
        .onHover { inside in
            if inside { selection.highlighted = tool }
            else if selection.highlighted == tool { selection.highlighted = nil }
        }
        .accessibilityLabel(tool.title)
        .accessibilityHint("按 \(number) 选择")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
