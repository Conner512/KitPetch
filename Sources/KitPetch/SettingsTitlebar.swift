import AppKit
import Combine

extension SettingsSection {
    var toolbarID: NSToolbarItem.Identifier {
        // Identifiers must not change with the localized title.
        switch self {
        case .general: .init("settings.general")
        case .screenshot: .init("settings.capture")
        case .clipboard: .init("settings.clipboard")
        case .island: .init("settings.island")
        case .assistant: .init("settings.assistant")
        case .menuBar: .init("settings.menuBar")
        case .hotkeys: .init("settings.shortcuts")
        case .privacy: .init("settings.privacy")
        case .updates: .init("settings.updates")
        }
    }
}

/// The window retains this accessory, including the weak toolbar delegate.
/// AppKit owns the traffic lights, toolbar selection and titlebar layout.
@MainActor
final class SettingsTitlebar: NSTitlebarAccessoryViewController, NSToolbarDelegate, NSSearchFieldDelegate {
    private weak var controller: AppController?
    private let toolbar = NSToolbar(identifier: "KitPetch.Settings")
    private let search = NSSearchField()
    private let help = NSButton()
    private var subscriptions = Set<AnyCancellable>()
    private let ids = SettingsSection.allCases.map(\.toolbarID)

    func install(on window: NSWindow, controller: AppController) {
        self.controller = controller
        window.tabbingMode = .disallowed
        window.toolbarStyle = .preference
        // Let the window background extend under the system accessory.
        // A separate vibrant titlebar can wash out the dark search field.
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .automatic
        toolbar.allowsUserCustomization = false
        if #available(macOS 15, *) { toolbar.allowsDisplayModeCustomization = false }
        toolbar.displayMode = .iconAndLabel
        toolbar.delegate = self
        window.toolbar = toolbar

        let bar = NSView(frame: NSRect(x: 0, y: 0, width: 204, height: 30))
        search.placeholderString = "搜索设置"
        search.setAccessibilityLabel("搜索设置")
        search.toolTip = "搜索设置（⌘F）"
        search.delegate = self
        search.frame = NSRect(x: 0, y: 3, width: 154, height: 24)
        search.autoresizingMask = [.minYMargin, .maxYMargin]
        help.title = ""
        help.bezelStyle = .helpButton
        help.toolTip = "使用帮助"
        help.setAccessibilityLabel("使用帮助")
        help.frame = NSRect(x: 162, y: 2, width: 26, height: 26)
        help.autoresizingMask = [.minYMargin, .maxYMargin]
        help.target = self
        help.action = #selector(showHelp)
        bar.addSubview(search)
        bar.addSubview(help)
        view = bar
        layoutAttribute = .right
        window.addTitlebarAccessoryViewController(self)

        controller.$section.removeDuplicates().sink { [weak self, weak window] tab in
            window?.title = tab.title
            self?.toolbar.selectedItemIdentifier = tab.toolbarID
        }.store(in: &subscriptions)
        controller.$settingsSearch.removeDuplicates().sink { [weak self] text in
            guard let self, search.stringValue != text else { return }
            search.stringValue = text
        }.store(in: &subscriptions)
        controller.$showingSettingsHelp.removeDuplicates().sink { [weak self] showing in
            guard let self else { return }
            for item in toolbar.items where ids.contains(item.itemIdentifier) {
                item.isEnabled = !showing
            }
            search.isEnabled = !showing
            help.isEnabled = !showing
        }.store(in: &subscriptions)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // Native preference spacing keeps all nine tabs visible at the minimum width.
        ids
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = SettingsSection.allCases.first(where: { $0.toolbarID == identifier }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.title
        item.possibleLabels = Set(SettingsSection.allCases.map(\.title))
        item.toolTip = tab.subtitle
        item.image = NSImage(systemSymbolName: tab.icon, accessibilityDescription: tab.title)
        item.isBordered = false
        item.autovalidates = false
        item.target = self
        item.action = #selector(changePane(_:))
        return item
    }

    @objc private func changePane(_ sender: NSToolbarItem) {
        guard let controller, !controller.showingSettingsHelp,
              let tab = SettingsSection.allCases.first(where: { $0.toolbarID == sender.itemIdentifier }) else { return }
        controller.selectSettingsPane(tab)
    }

    @objc private func showHelp() {
        controller?.showingSettingsHelp = true
    }

    func focusSearch() {
        guard search.isEnabled else { return }
        controller?.keys.cancelRecording()
        search.window?.makeFirstResponder(search)
        search.selectText(nil)
    }

    func controlTextDidChange(_ obj: Notification) {
        controller?.settingsSearch = search.stringValue
    }

    func searchFieldDidEndSearching(_ sender: NSSearchField) {
        if sender.stringValue.isEmpty, controller?.settingsSearch.isEmpty == false {
            controller?.settingsSearch = ""
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let controller, !textView.hasMarkedText() else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            guard !search.stringValue.isEmpty,
                  let match = SettingsSection.results(for: search.stringValue).first else { return false }
            controller.selectSettingsPane(match)
        case #selector(NSResponder.cancelOperation(_:)):
            controller.settingsSearch = ""
            search.window?.makeFirstResponder(nil)
        default:
            return false
        }
        return true
    }
}

extension SettingsStyle {
    @MainActor static func frame(content: CGSize, in visible: CGRect, window: NSWindow) -> CGRect {
        let full = window.frameRect(forContentRect: CGRect(origin: .zero, size: content))
        let width = min(full.width, visible.width - 12)
        let height = min(full.height, visible.height - 12)
        return CGRect(x: floor(visible.midX - width / 2), y: floor(visible.midY - height / 2),
                      width: width, height: height)
    }
}
