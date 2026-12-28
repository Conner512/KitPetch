enum AssistantAction: String, CaseIterable, Hashable, Codable {
    case area, window, palette, clipboard, screen, scroll, recording, text, restore, plain, collapsePins, restorePins, presentation, more

    var shortcut: ShortcutAction? {
        switch self {
        case .area: .area
        case .window: .window
        case .palette: .allInOne
        case .clipboard: .history
        case .screen: .screen
        case .scroll: .scroll
        case .recording: .video
        case .presentation: .presentation
        case .text: .screenText
        case .restore: .restorePreview
        case .plain: .plainText
        case .collapsePins: .collapsePins
        case .restorePins: .restorePins
        case .more: nil
        }
    }

    var title: String {
        switch self {
        case .palette: "截图菜单"
        case .clipboard: "呼出剪贴板"
        case .collapsePins: "收起贴图"
        case .restorePins: "恢复贴图"
        default: shortcut?.title ?? "更多"
        }
    }

    var icon: String { shortcut?.icon ?? "ellipsis" }
}

struct AssistantPreferences: Codable, Equatable {
    static let home: [AssistantAction] = [.area, .window, .palette, .clipboard]
    static let capacity = 6
    static let scaleRange = (2.0 / 3.0)...1.5
    private static let submenu: [AssistantAction] = [.screen, .scroll, .recording, .text]

    var enabled: Bool
    var remember: Bool
    var dotAppearance: Appearance
    var scale: Double {
        didSet { scale = Self.validatedScale(scale) }
    }
    var pages: [[AssistantAction]] {
        didSet { pages = Self.validated(pages) }
    }

    init(enabled: Bool = true, remember: Bool = true, pages: [[AssistantAction]] = [Self.home],
         scale: Double = 1, dotAppearance: Appearance = .system) {
        self.enabled = enabled
        self.remember = remember
        self.dotAppearance = dotAppearance
        self.scale = Self.validatedScale(scale)
        self.pages = Self.validated(pages)
    }

    // Ignore unrecognized actions from newer versions without losing preferences
    // for the rest of KitPetch, especially clipboard privacy settings.
    init(from decoder: Decoder) throws {
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        let names = (try? values?.decode([[String]].self, forKey: .pages)) ?? []
        self.init(enabled: (try? values?.decode(Bool.self, forKey: .enabled)) ?? true,
                  remember: (try? values?.decode(Bool.self, forKey: .remember)) ?? true,
                  pages: names.map { $0.compactMap(AssistantAction.init(rawValue:)) },
                  scale: (try? values?.decode(Double.self, forKey: .scale)) ?? 1,
                  dotAppearance: (try? values?.decode(Appearance.self, forKey: .dotAppearance)) ?? .system)
    }

    private static func validatedScale(_ value: Double) -> Double {
        guard value.isFinite else { return 1 }
        return min(scaleRange.upperBound, max(scaleRange.lowerBound, value))
    }

    // A single More item links to the following page. Adding one creates its
    // page, removing it discards exactly the now-unreachable descendants.
    private static func validated(_ pages: [[AssistantAction]]) -> [[AssistantAction]] {
        var result = [[AssistantAction]]()
        for page in pages {
            var items = [AssistantAction]()
            for action in page where !items.contains(action) {
                items.append(action)
                if items.count == capacity { break }
            }
            if items.isEmpty { break }
            result.append(items)
            if !items.contains(.more) { return result }
        }
        result.append(result.isEmpty ? home : submenu)
        return result
    }

    func openingLevel(last: Int) -> Int {
        remember && pages.indices.contains(last) ? last : 0
    }

    private mutating func edit(_ level: Int, _ change: (inout [AssistantAction]) -> Void) {
        guard pages.indices.contains(level) else { return }
        var page = pages[level]
        change(&page)
        guard (1...Self.capacity).contains(page.count), Set(page).count == page.count else { return }
        pages[level] = page
    }

    mutating func add(_ action: AssistantAction, at level: Int) {
        edit(level) { $0.append(action) }
    }

    mutating func replace(at index: Int, in level: Int, with action: AssistantAction) {
        edit(level) { if $0.indices.contains(index) { $0[index] = action } }
    }

    mutating func remove(at index: Int, in level: Int) {
        edit(level) { if $0.indices.contains(index) { $0.remove(at: index) } }
    }

    mutating func move(from: Int, to: Int, in level: Int) {
        edit(level) { page in
            guard page.indices.contains(from), page.indices.contains(to) else { return }
            page.insert(page.remove(at: from), at: to)
        }
    }
}
