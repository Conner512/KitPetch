/// One interactive picker at a time. A running video can share the display
/// with a still capture; a scrolling stitch must finish before the next tool.
enum ShortcutRoute {
    case invoke, replaceStill, replaceSelection, wait, finish, finishAndSwitch

    static func resolve(_ action: ShortcutAction, stillActive: Bool,
                        session: (CaptureTool, CapturePhase)?) -> Self {
        // A paste belongs to the current text field. Never defer it across
        // the dismissal of a window or the finalization of a recording.
        if action == .plainText { return .invoke }
        // Keep previews, pins and their animations out of active captures.
        if action == .restorePreview || ShortcutAction.pinCommands.contains(action) {
            return stillActive || session != nil ? .wait : .invoke
        }
        if stillActive { return .replaceStill }
        guard let (tool, phase) = session else { return .invoke }
        switch phase {
        case .selecting: return .replaceSelection
        case .starting, .saving: return .wait
        case .running, .paused:
            if action == .history { return .invoke }
            if action == .allInOne || action.rawValue == tool.rawValue { return .finish }
            if tool == .video, action != .scroll { return .invoke }
            return .finishAndSwitch
        }
    }
}
