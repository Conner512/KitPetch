/// Shared commands use their ShortcutAction identifiers, independent of language.
enum MenuCommand: String, CaseIterable, Codable {
    case area, window, screen, allInOne, screenText, video, videoWindow, videoScreen
    case scroll, restorePreview, presentation
    case history, pauseHistory, plainText
    case collapsePins, restorePins, closePins
    case shelf, help
}

enum MenuGroup: String, CaseIterable {
    case capture, clipboard, pins, other

    var commands: [MenuCommand] {
        switch self {
        case .capture:
            [.area, .window, .screen, .allInOne, .screenText, .video, .videoWindow, .videoScreen,
             .scroll, .restorePreview, .presentation]
        case .clipboard: [.history, .pauseHistory, .plainText]
        case .pins: [.collapsePins, .restorePins, .closePins]
        case .other: [.shelf, .help]
        }
    }
}

struct MenuPreferences: Codable, Equatable {
    // Keep these launch defaults fixed. Adding a command to a group makes it
    // hidden and unread, including for people who never edited their menu.
    private static let defaults: Set<MenuCommand> = [
        .area, .window, .screen, .allInOne, .screenText, .video, .videoWindow, .videoScreen,
        .history, .pauseHistory, .collapsePins, .restorePins
    ]
    private static let original = defaults.union([.scroll, .restorePreview, .plainText, .closePins, .shelf, .help])
    private var order = MenuGroup.allCases.flatMap(\.commands)
    private(set) var visible = Self.defaults
    private var viewed = Self.original

    init() {}

    // A future ID or a damaged layout must not reset other preferences.
    // Rebuild fixed groups and append new items after existing ones.
    init(from decoder: Decoder) throws {
        self.init()
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        func read(_ key: CodingKeys) -> [MenuCommand]? {
            (try? values.decode([String].self, forKey: key))?.compactMap(MenuCommand.init(rawValue:))
        }
        if let saved = read(.order) {
            order = MenuGroup.allCases.flatMap { group -> [MenuCommand] in
                var remaining = Set(group.commands)
                return (saved + group.commands).filter { remaining.remove($0) != nil }
            }
        }
        if let saved = read(.visible) { visible = Set(saved) }
        if let saved = read(.viewed) { viewed = Set(saved) }
    }

    func commands(in group: MenuGroup) -> [MenuCommand] {
        order.filter(group.commands.contains)
    }

    func isNew(_ command: MenuCommand) -> Bool { !viewed.contains(command) }

    mutating func markViewed(_ command: MenuCommand) { viewed.insert(command) }

    mutating func show(_ command: MenuCommand, _ enabled: Bool) {
        markViewed(command)
        if enabled { visible.insert(command) } else { visible.remove(command) }
    }

    mutating func move(_ source: MenuCommand, to target: MenuCommand) {
        guard source != target, MenuGroup.allCases.contains(where: {
            $0.commands.contains(source) && $0.commands.contains(target)
        }), let from = order.firstIndex(of: source), let to = order.firstIndex(of: target) else { return }
        order.insert(order.remove(at: from), at: to)
    }

    mutating func resetLayout() {
        order = MenuGroup.allCases.flatMap(\.commands)
        visible = Self.defaults
    }
}
