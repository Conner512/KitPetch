import SwiftUI

func menuText(_ key: String) -> String {
    RecordingStrings.text(key, table: "Menu")
}

extension MenuCommand {
    var shortcut: ShortcutAction? { ShortcutAction(rawValue: rawValue) }
    var title: String { self == .presentation ? ShortcutAction.presentation.title : menuText(rawValue) }
    var icon: String {
        switch self {
        case .videoWindow: "macwindow"
        case .videoScreen: "display"
        case .pauseHistory: "pause.circle"
        case .closePins: "pin.slash"
        case .shelf: "menubar.rectangle"
        case .help: "questionmark.circle"
        default: shortcut?.icon ?? "circle"
        }
    }
}

@MainActor
struct MenuSettings: View {
    @ObservedObject var controller: AppController
    @ViewState private var canRestore = false

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsStyle.groupSpacing) {
            HStack(spacing: 18) {
                Text(menuText("instructions"))
                    .font(SettingsStyle.note).foregroundStyle(KP.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(menuText("reset")) { controller.prefs.menu.resetLayout() }
                    .fixedSize()
            }
            ForEach(MenuGroup.allCases, id: \.self) { group in
                MenuSettingsGroup(group: group, layout: $controller.prefs.menu)
                if group == .pins, canRestore, !controller.prefs.menu.visible.contains(.restorePins) {
                    // Remain reachable even with no assistant or restore shortcut.
                    Button(menuText("restoreNow")) { controller.handle(.restorePins) }
                        .disabled(controller.isCapturing)
                }
            }
            Text(menuText("fixed")).font(SettingsStyle.note).foregroundStyle(KP.muted)
        }
        .onReceive(controller.panels.$collapsedPins) { canRestore = !$0.isEmpty }
    }
}

private struct MenuSettingsGroup: View {
    let group: MenuGroup
    @Binding var layout: MenuPreferences
    @ViewState private var dragging: MenuCommand?
    @ViewState private var destination: MenuCommand?
    private let height: CGFloat = 40
    private var items: [MenuCommand] { layout.commands(in: group) }

    var body: some View {
        SettingsGroup(menuText(group.rawValue)) {
            ForEach(Array(items.enumerated()), id: \.element) { index, command in
                row(command, index: index)
                    .overlay(alignment: .bottom) {
                        if command != items.last { KPDivider() }
                    }
                    .background {
                        if destination == command {
                            RoundedRectangle(cornerRadius: 8).fill(KP.highlight)
                            if let dragging, let from = items.firstIndex(of: dragging), from != index {
                                VStack(spacing: 0) {
                                    if from < index { Spacer() }
                                    Capsule().fill(KP.accent).frame(height: 2)
                                    if from > index { Spacer() }
                                }
                            }
                        }
                    }
                    .opacity(dragging == command ? 0.5 : 1)
            }
        }
    }

    private func row(_ command: MenuCommand, index: Int) -> some View {
        let enabled = Binding(get: { layout.visible.contains(command) },
                              set: { layout.show(command, $0) })
        return HStack(spacing: 10) {
            Toggle(isOn: enabled) {
                HStack(spacing: 10) {
                    Image(systemName: command.icon).frame(width: 22).foregroundStyle(KP.accent)
                        .accessibilityHidden(true)
                    Text(command.title).fontWeight(.medium)
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("menu." + command.rawValue)
            if layout.isNew(command) {
                Button { layout.markViewed(command) } label: {
                    Circle().fill(.red).frame(width: 7, height: 7)
                        .frame(width: 26, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(menuText("new"))
                .accessibilityLabel(command.title + " · " + menuText("new"))
            }
            Spacer()
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(KP.muted).frame(width: 32, height: height)
                .overlay {
                    MenuDragHandle(command: command) { steps, ended in
                        let end = index + steps
                        dragging = ended ? nil : command
                        destination = !ended && items.indices.contains(end) ? items[end] : nil
                        if ended && steps != 0 { move(command, to: end) }
                    }
                }
                .help(menuText("drag"))
                .accessibilityLabel(command.title + " · " + menuText("drag"))
                .accessibilityAdjustableAction { direction in
                    move(command, to: index + (direction == .increment ? 1 : -1))
                }
        }
        .frame(height: height)
        .contentShape(Rectangle())
        .contextMenu {
            Button(menuText("up")) { move(command, to: index - 1) }.disabled(index == 0)
            Button(menuText("down")) { move(command, to: index + 1) }.disabled(index == items.count - 1)
        }
    }

    private func move(_ command: MenuCommand, to index: Int) {
        guard items.indices.contains(index) else { return }
        layout.move(command, to: items[index])
    }
}

/// Track in the handle’s local coordinates, including movement caused by
/// autoscrolling. No interim layout writes or drag data on the pasteboard.
private struct MenuDragHandle: NSViewRepresentable {
    let command: MenuCommand
    var update: (Int, Bool) -> Void

    final class Grip: NSView {
        var update: ((Int, Bool) -> Void)?

        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) { update?(0, false) }
        override func mouseDragged(with event: NSEvent) {
            autoscroll(with: event)
            track(event, ended: false)
        }
        override func mouseUp(with event: NSEvent) { track(event, ended: true) }

        private func track(_ event: NSEvent, ended: Bool) {
            let point = convert(event.locationInWindow, from: nil)
            guard !bounds.isEmpty else { return }
            update?(Int(floor((bounds.maxY - point.y) / bounds.height)), ended)
        }
    }

    func makeNSView(context: Context) -> Grip {
        let view = Grip()
        view.identifier = .init("menu.reorder." + command.rawValue)
        return view
    }
    func updateNSView(_ view: Grip, context: Context) { view.update = update }
}
