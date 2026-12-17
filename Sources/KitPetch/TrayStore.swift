import AppKit
import Combine

/// A session-only list of references. No file contents are read into the tray,
/// and no operation here moves a source file or removes it from disk.
@MainActor
final class TrayStore: NSObject, ObservableObject, NSDraggingSource {
    @Published private(set) var files: [URL] = []
    @Published private(set) var selection: Set<URL> = []
    @Published private(set) var isDraggingOut = false
    @Published private(set) var notice: String?
    private var anchor: URL?

    var selectedFiles: [URL] { files.filter(selection.contains) }
    var allSelected: Bool { !files.isEmpty && selection.count == files.count }

    /// Read file URLs only. File promises and accompanying text or image
    /// previews do not identify a file that the user has already saved.
    @discardableResult
    func accept(_ pasteboard: NSPasteboard) -> Bool {
        guard let items = pasteboard.pasteboardItems else { return false }
        return accept(items: items)
    }

    @discardableResult
    func accept(items: [NSPasteboardItem]) -> Bool {
        guard !isDraggingOut, (1...FileReferences.maxCount).contains(items.count) else { return false }
        var urls = [URL]()
        var remaining = FileReferences.maxBytes
        for item in items {
            guard item.types.contains(.fileURL), let raw = item.string(forType: .fileURL),
                  raw.utf8.count <= remaining, let url = FileReferences.parse(raw) else { return false }
            remaining -= raw.utf8.count
            urls.append(url)
        }
        return add(urls)
    }

    @discardableResult
    func add(_ urls: [URL]) -> Bool {
        guard !isDraggingOut, FileReferences.available(urls) else { return false }
        var known = Set(files)
        var additions = [URL]()
        for url in urls where known.insert(url).inserted { additions.append(url) }
        guard known.count <= FileReferences.maxCount else { return false }
        if !additions.isEmpty { files.append(contentsOf: additions) }
        selection = Set(urls)
        anchor = urls.first
        notice = nil
        return true
    }

    func select(_ file: URL, modifiers: NSEvent.ModifierFlags = []) {
        guard !isDraggingOut, let index = files.firstIndex(of: file) else { return }
        notice = nil
        if modifiers.contains(.shift), let anchor, let start = files.firstIndex(of: anchor) {
            let range = Set(files[min(start, index)...max(start, index)])
            selection = modifiers.contains(.command) ? selection.union(range) : range
        } else {
            anchor = file
            if modifiers.contains(.command) {
                if !selection.insert(file).inserted { selection.remove(file) }
            } else {
                selection = [file]
            }
        }
    }

    func toggleAll() {
        guard !isDraggingOut else { return }
        selection = allSelected ? [] : Set(files)
        anchor = nil
        notice = nil
    }

    func removeSelected() {
        guard !isDraggingOut, !selection.isEmpty else { return }
        files.removeAll(where: selection.contains)
        selection = []
        anchor = nil
        notice = nil
    }

    var nameList: String {
        selectedFiles.map {
            // A macOS filename may itself contain a line break.
            FileReferences.name($0).components(separatedBy: .newlines).joined(separator: " ")
        }.joined(separator: "\n")
    }

    /// Finder collapses a multi-selection to one item on a click, but not
    /// when the same mouse-down turns into a drag of the selected group.
    func dragItems(startingAt file: URL, point: NSPoint) -> [NSDraggingItem] {
        guard !isDraggingOut, files.contains(file) else { return [] }
        if !selection.contains(file) { select(file) }
        let urls = selectedFiles
        guard FileReferences.available(urls) else {
            notice = "文件已移动或不可用，请重新拖入"
            return []
        }
        notice = nil
        return urls.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(NSRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40),
                                  contents: FileReferences.icon(for: url))
            return item
        }
    }

    static let offeredOperation: NSDragOperation = .copy

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        Self.offeredOperation
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        isDraggingOut = true
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDraggingOut = false
    }
}
