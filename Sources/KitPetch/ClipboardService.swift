import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Narrow seam for deterministic tests. No test needs the system pasteboard.
protocol ClipboardBoard: AnyObject {
    var changeCount: Int { get }
    var pasteboardItems: [NSPasteboardItem]? { get }
    var boardTypes: [NSPasteboard.PasteboardType] { get }
    var boardSource: String? { get }
    var legacyFilePaths: [String]? { get }
    var clipboardAccessNote: String? { get }
    @discardableResult func clearContents() -> Int
    func prepareLocalWrite() -> Int
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool
}

extension ClipboardBoard {
    var boardTypes: [NSPasteboard.PasteboardType] { [] }
    var boardSource: String? { nil }
    var legacyFilePaths: [String]? { nil }
    func prepareLocalWrite() -> Int { clearContents() }
}

private extension NSPasteboard.PasteboardType {
    static let legacyFilenames = Self("NSFilenamesPboardType")
    static let sourceApp = Self("org.nspasteboard.source")
}

extension NSPasteboard: ClipboardBoard {
    // Deprecated names may only be exposed by the pasteboard as a whole.
    var boardTypes: [NSPasteboard.PasteboardType] { types ?? [] }
    var boardSource: String? { string(forType: .sourceApp) }
    var legacyFilePaths: [String]? { propertyList(forType: .legacyFilenames) as? [String] }
    func prepareLocalWrite() -> Int { prepareForNewContents(with: .currentHostOnly) }

    var clipboardAccessNote: String? {
        #if compiler(>=6.1)
        if #available(macOS 15.4, *) {
            return Self.kitPetchAccessNote(for: accessBehavior)
        }
        #endif
        return nil
    }

    #if compiler(>=6.1)
    @available(macOS 15.4, *)
    static func kitPetchAccessNote(for behavior: NSPasteboard.AccessBehavior) -> String? {
        // Let macOS handle the initial prompt on the first eligible copy.
        // Do not trigger more prompts by polling a board in Ask mode.
        let recovery = "\n在“系统设置 › 隐私与安全 › 从其他 App 粘贴”中允许 KitPetch 始终读取，即可恢复记录。"
        switch behavior {
        case .default, .alwaysAllow: return nil
        case .ask: return "系统设为“询问”，已暂停记录其他 App 的复制内容。" + recovery
        case .alwaysDeny: return "系统已禁止读取其他 App 的复制内容。" + recovery
        @unknown default: return "暂时无法确认剪贴板访问权限。" + recovery
        }
    }
    #endif
}

// AppKit can return a null Objective-C reference for its "non-null" general
// pasteboard when no pasteboard daemon is reachable. Keep that reference out
// of Swift protocol existential dispatch. Also defer access until needed.
private final class SystemBoard: ClipboardBoard {
    private var current: NSPasteboard? { NSPasteboard.general }
    var changeCount: Int { current?.changeCount ?? -1 }
    var pasteboardItems: [NSPasteboardItem]? { current?.pasteboardItems }
    var boardTypes: [NSPasteboard.PasteboardType] { current?.boardTypes ?? [] }
    var boardSource: String? { current?.boardSource }
    var legacyFilePaths: [String]? { current?.legacyFilePaths }
    var clipboardAccessNote: String? {
        guard let current else { return "系统剪贴板暂时不可用，请在登录桌面后重试。" }
        return current.clipboardAccessNote
    }
    func clearContents() -> Int { current?.clearContents() ?? -1 }
    func prepareLocalWrite() -> Int { current?.prepareLocalWrite() ?? -1 }
    func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool {
        current?.writeObjects(objects) ?? false
    }
}

struct ClipboardForeground: Equatable {
    let pid: pid_t
    let bundleID: String?
    let name: String?

    @MainActor static func current() -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return Self(pid: app.processIdentifier, bundleID: app.bundleIdentifier, name: app.localizedName)
    }
}

@MainActor
final class ClipboardService {
    var onNew: ((ClipContent, String) -> Void)?
    var onError: ((String) -> Void)?

    private let board: ClipboardBoard
    private let foreground: @MainActor () -> ClipboardForeground?
    private let destination: @MainActor () -> ClipboardPasteTarget?
    private var timer: Timer?
    private var exclusions = Set<String>()
    private var lastForeground: ClipboardForeground?
    private var seen = 0
    private var reportedRestriction = false
    private var target: ClipboardPasteTarget?
    private var pending: Task<Void, Never>?
    private var copiedFile: (url: URL, generation: Int, lease: RecordingScratch?)?
    private var checkLease: Task<Void, Never>?
    private struct PlainSwap {
        let original: NSPasteboardItem
        let text: String
        let marker: String
        let generation: Int
    }
    private var plainSwap: PlainSwap?
    private var imports = [Incoming]()
    private var converting = false

    private static let internalType = NSPasteboard.PasteboardType("app.kitpetch.internal-copy")
    private static let internalMarker = "1"
    private static let skipTypes: Set<NSPasteboard.PasteboardType> = [
        internalType, .init("org.nspasteboard.TransientType"),
        .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.AutoGeneratedType"),
        .init("com.agilebits.onepassword"), .init("com.typeit4me.clipping"),
        .init("de.petermaurer.TransientPasteboardType"), .init("Pasteboard generator type")
    ]
    private static let promises: Set<NSPasteboard.PasteboardType> = [
        .init("NSFilesPromisePboardType"), .init("com.apple.filepromise"),
        .init("com.apple.pasteboard.promised-file-url"), .init("com.apple.pasteboard.promised-file-content-type")
    ]
    private static let blockedPlainTypes = skipTypes.subtracting([internalType])
        .union(promises).union([.fileURL, .legacyFilenames])

    init(board: ClipboardBoard? = nil,
         foreground: @escaping @MainActor () -> ClipboardForeground? = { ClipboardForeground.current() },
         destination: @escaping @MainActor () -> ClipboardPasteTarget? = { SystemPasteTarget() }) {
        self.board = board ?? SystemBoard()
        self.foreground = foreground
        self.destination = destination
    }

    deinit {
        timer?.invalidate()
        pending?.cancel()
        checkLease?.cancel()
    }

    var accessNote: String? { board.clipboardAccessNote }
    var changeCount: Int { board.changeCount }

    /// Only track a file we actually wrote. Reading arbitrary pasteboard data
    /// would violate history exclusions and can trigger a system permission prompt.
    func copyGeneration(for url: URL) -> Int? {
        guard let copiedFile, copiedFile.url == url, copiedFile.generation == board.changeCount else { return nil }
        return copiedFile.generation
    }

    func monitor(enabled: Bool, excluding: Set<String>) {
        let newExclusions = Set(excluding.map { $0.lowercased() })
        if enabled, timer != nil, newExclusions == exclusions { return }
        stop()
        exclusions = newExclusions
        guard enabled else { return }
        // Start from the current generation without reading its data, including
        // after a pause or an exclusion-list change.
        seen = board.changeCount
        lastForeground = foreground()
        let clock = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        clock.tolerance = 0.04
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        imports.removeAll()
        lastForeground = nil
        reportedRestriction = false
    }

    func shutdown() {
        stop()
        pending?.cancel()
        releaseFile()
        restoreFormatting()
        target = nil
    }

    /// When clearing history without clearing the system board.
    func discardPendingCopy() {
        imports.removeAll()
        seen = board.changeCount
    }

    func poll() {
        guard let clock = timer else { return }
        let previous = lastForeground
        let current = foreground()
        lastForeground = current
        let count = board.changeCount
        if let copiedFile, copiedFile.generation != count { releaseFile() }
        guard count != seen else { return }
        // The pasteboard daemon may not yet be reachable when waking up.
        // Its first readable generation becomes the baseline, never a copy.
        let hasBaseline = seen >= 0
        seen = count
        guard hasBaseline, count >= 0 else { return }
        guard !isExcluded(previous?.bundleID), !isExcluded(current?.bundleID) else { return }
        if let note = accessNote {
            imports.removeAll()
            if !reportedRestriction {
                reportedRestriction = true
                onError?(note)
            }
            return
        }
        reportedRestriction = false
        // Inspect metadata on *every* item before requesting any representation.
        let types = board.boardTypes
        guard Self.skipTypes.isDisjoint(with: types) else { return }
        let items = board.pasteboardItems ?? []
        guard items.allSatisfy({ Self.skipTypes.isDisjoint(with: $0.types) }),
              board.changeCount == count else { return }
        var origins = [String]()
        for item in items where item.types.contains(.sourceApp) {
            guard let origin = item.string(forType: .sourceApp), !isExcluded(origin) else { return }
            origins.append(origin)
        }
        // Legacy providers can attach the source to the board only. As with
        // item-level declarations, skip the copy if the marker is unreadable.
        if types.contains(.sourceApp), origins.isEmpty {
            guard board.changeCount == count, let origin = board.boardSource, !isExcluded(origin) else { return }
            origins.append(origin)
        }
        guard timer === clock, count == seen, board.changeCount == count else { return }
        let stable = previous == current ? current : nil
        var allTypes = Set(types)
        for item in items { allTypes.formUnion(item.types) }
        let formats = Array(allTypes)
        var source = ClipboardSource.identify(origins: origins, types: formats, stable: stable, fileURL: nil)
        guard !source.excludedIDs.contains(where: isExcluded) else { return }
        // Some tools publish the image and its URL in two items. Accept
        // that exact shape only for a recognized screenshot, never by
        // taking the first item from an arbitrary mixed file selection.
        let pair = Self.screenshotPair(items, types: allTypes)
        var rejectedFileList = false
        let incoming = Self.read(pair.map { [$0.file] } ?? items, types: types, legacyPaths: { board.legacyFilePaths }) {
            rejectedFileList = true
        }
        guard timer === clock, count == seen, board.changeCount == count else { return }
        if rejectedFileList {
            onError?("文件列表无效或过大，已跳过。最多可记录 \(FileReferences.maxCount) 项，路径合计不超过 2 MiB。")
            return
        }
        guard var payload = incoming else { return }
        // Validate the entire file selection before considering any bitmap.
        // Finder can attach a preview to a file, including a saved screenshot.
        if case .files(let urls, _) = payload, urls.count == 1, let url = urls.first,
           ClipboardScreenshot.isStill(url), Self.promises.isDisjoint(with: allTypes) {
            source = ClipboardSource.identify(origins: origins, types: formats, stable: stable, fileURL: url)
            guard !source.excludedIDs.contains(where: isExcluded) else { return }
            let finder = ClipboardSource.isFinder(origins: origins, types: formats) ||
                (stable?.bundleID?.lowercased() == "com.apple.finder" && source.screenshotBundleID == nil)
            if !finder {
                let unknown = origins.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                let named = unknown && ClipboardSource.screenshotFilename(url) != nil
                if (source.screenshotBundleID != nil || (named && pair == nil)),
                   let item = pair?.image ?? items.first, let data = Self.bitmap(item, allowGIF: false) {
                    payload = .bitmap(data)
                } else if source.screenshotBundleID != nil,
                          ClipboardSource.screenshotDirectory(url) != nil {
                    payload = .temporaryScreenshot(url)
                }
            }
        }
        if pair != nil, case .files = payload { return }
        // Reading a lazy representation can synchronously replace the board.
        guard timer === clock, count == seen, board.changeCount == count else { return }
        let size = payload.size
        guard size <= Self.maxQueuedBytes else { reportTooLarge(); return }
        if case .text = payload, size > HistoryStore.textLimit { reportTooLarge(); return }
        guard imports.count < 32, imports.reduce(size, { $0 + $1.payload.size }) <= Self.maxQueuedBytes else {
            onError?("待处理的内容过多，已跳过本次复制。")
            return
        }
        imports.append(Incoming(payload: payload, source: source.label))
        importNext()
    }

    // Keep one encoder and a bounded FIFO. Text copied while TIFF is encoding
    // must still be newer than that image. AppKit stays on the main actor.
    nonisolated private static let maxQueuedBytes = 128 * 1_024 * 1_024
    private struct Incoming {
        let id = UUID()
        let payload: Payload
        let source: String
    }
    private enum Payload: Sendable {
        case text(String), bitmap(Data), files([URL], byteCount: Int), temporaryScreenshot(URL)

        var size: Int {
            switch self {
            case .text(let text): return text.utf8.count
            case .bitmap(let bytes): return bytes.count
            case .files(_, let byteCount): return byteCount
            case .temporaryScreenshot(let url): return url.absoluteString.utf8.count
            }
        }

        // File-only candidates hold just a URL while queued. Only the
        // single background converter can open one verified temporary file.
        nonisolated func convertedPNG() -> Data? {
            switch self {
            case .bitmap(let bytes): return ClipboardService.convert(bytes)
            case .temporaryScreenshot(let url):
                guard let bytes = ClipboardScreenshot.read(url, limit: ClipboardService.maxQueuedBytes) else { return nil }
                return ClipboardService.convert(bytes, requireStill: true)
            case .text, .files: return nil
            }
        }
    }

    private func importNext() {
        while !converting, let first = imports.first {
            switch first.payload {
            case .text(let value):
                imports.removeFirst()
                onNew?(.text(value), first.source)
            case .files(let urls, _):
                imports.removeFirst()
                onNew?(.files(urls), first.source)
            case .bitmap, .temporaryScreenshot:
                converting = true
                let id = first.id, payload = first.payload
                Task { [weak self] in
                    // A pause, new exclusion or clear may predate this task.
                    guard self?.imports.first?.id == id else {
                        self?.finishConversion(nil, id: id)
                        return
                    }
                    let png = await Task.detached(priority: .userInitiated) {
                        autoreleasepool { payload.convertedPNG() }
                    }.value
                    self?.finishConversion(png, id: id)
                }
            }
        }
    }

    private func finishConversion(_ png: Data?, id: UUID) {
        converting = false
        // A pause, clear, new exclusion, or local write may have invalidated
        // the whole queue while ImageIO was running.
        if let first = imports.first, first.id == id {
            imports.removeFirst()
            if let png { onNew?(.image(png), first.source) }
            else if case .temporaryScreenshot(let url) = first.payload {
                // Keep the original file semantics when the temporary file
                // has disappeared, changed or failed the safety checks.
                onNew?(.files([url]), first.source)
            } else { reportTooLarge() }
        }
        importNext()
    }

    private func reportTooLarge() {
        onError?("已跳过过大或无法读取的内容。文本上限 2 MiB，图片上限 4800 万像素、PNG 64 MiB。")
    }

    private func isExcluded(_ id: String?) -> Bool {
        guard let id else { return false }
        return exclusions.contains(id.lowercased())
    }

    /// Direct image paste shares the Finder and bitmap parser. A copy made
    /// inside KitPetch is safe to paste without starting a new history entry.
    static func editorInput(board: ClipboardBoard? = nil) throws -> EditorImageInput {
        let board = board ?? SystemBoard()
        let revision = board.changeCount
        let types = board.boardTypes
        let blocked = skipTypes.subtracting([internalType]).union(promises)
        guard blocked.isDisjoint(with: types), let items = board.pasteboardItems,
              items.allSatisfy({ blocked.isDisjoint(with: $0.types) }),
              let input = read(items, types: types, legacyPaths: { board.legacyFilePaths }, rejectList: {}),
              revision == board.changeCount else { throw EditorInsertionError.clipboard }
        switch input {
        case .files(let urls, _): return .files(urls)
        case .temporaryScreenshot(let url): return .files([url])
        case .bitmap(let data): return .data(data)
        case .text: throw EditorInsertionError.clipboard
        }
    }

    // A Finder selection is one history record. A corrupt item must never
    // become a filename string, thumbnail or a partial set of files.
    private static func read(_ items: [NSPasteboardItem], types: [NSPasteboard.PasteboardType],
                             legacyPaths: () -> [String]?, rejectList: () -> Void) -> Payload? {
        func filePayload(_ urls: [URL]) -> Payload? {
            guard let data = FileReferences.encode(urls) else { rejectList(); return nil }
            return .files(urls, byteCount: data.count)
        }
        if items.contains(where: { $0.types.contains(.fileURL) }) {
            guard items.count <= FileReferences.maxCount else { rejectList(); return nil }
            var urls = [URL]()
            var remaining = FileReferences.maxBytes
            for entry in items {
                guard entry.types.contains(.fileURL),
                      let raw = entry.string(forType: .fileURL) else { return nil }
                guard raw.utf8.count <= remaining else { rejectList(); return nil }
                remaining -= raw.utf8.count
                guard let url = FileReferences.parse(raw) else { return nil }
                urls.append(url)
            }
            return filePayload(urls)
        }
        // File promises describe future data. Never materialize a file or
        // use an accompanying preview in place of a promised URL.
        guard promises.isDisjoint(with: types),
              items.allSatisfy({ promises.isDisjoint(with: $0.types) }) else { return nil }
        if types.contains(.legacyFilenames) || items.contains(where: { $0.types.contains(.legacyFilenames) }) {
            guard items.count <= 1, let paths = legacyPaths(), !paths.isEmpty else { return nil }
            guard paths.count <= FileReferences.maxCount else { rejectList(); return nil }
            var remaining = FileReferences.maxBytes
            for path in paths {
                guard path.utf8.count <= remaining else { rejectList(); return nil }
                remaining -= path.utf8.count
                guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.utf8.contains(0) else { return nil }
            }
            // Specifying isDirectory avoids probing a disk or network share
            // simply because the clipboard changed.
            return filePayload(paths.map { URL(fileURLWithPath: $0, isDirectory: $0.hasSuffix("/")) })
        }
        guard !types.contains(.fileURL), let item = items.first else { return nil }
        // Multiple representations of a single copy count just once. Prefer
        // the bitmap over an accompanying URL or HTML alt text.
        if let bytes = bitmap(item, allowGIF: true) { return .bitmap(bytes) }
        for type in [NSPasteboard.PasteboardType.string, .URL] where item.types.contains(type) {
            guard let text = item.string(forType: type), !text.isEmpty else { continue }
            return .text(text)
        }
        return nil
    }

    private static let bitmaps: [NSPasteboard.PasteboardType] = [
        .png, .tiff, .init("public.jpeg"), .init("public.heic"), .init("public.heif"), .init("org.webmproject.webp")
    ]

    private static func screenshotPair(_ items: [NSPasteboardItem], types: Set<NSPasteboard.PasteboardType>)
        -> (file: NSPasteboardItem, image: NSPasteboardItem)? {
        guard items.count == 2, !types.contains(.legacyFilenames), promises.isDisjoint(with: types),
              let file = items.first(where: { $0.types.contains(.fileURL) }),
              let image = items.first(where: { !$0.types.contains(.fileURL) }),
              !file.types.contains(where: bitmaps.contains),
              image.types.contains(where: bitmaps.contains),
              !image.types.contains(.string), !image.types.contains(.URL) else { return nil }
        return (file, image)
    }

    private static func bitmap(_ item: NSPasteboardItem, allowGIF: Bool) -> Data? {
        for type in bitmaps where item.types.contains(type) {
            if let bytes = item.data(forType: type), !bytes.isEmpty { return bytes }
        }
        let gif = NSPasteboard.PasteboardType("com.compuserve.gif")
        return allowGIF && item.types.contains(gif) ? item.data(forType: gif) : nil
    }

    nonisolated private static func convert(_ bytes: Data, requireStill: Bool = false) -> Data? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              !requireStill || ClipboardScreenshot.isStill(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 48_000_000 / height else { return nil }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier {
            guard bytes.count <= HistoryStore.pngLimit else { return nil }
            return bytes
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let bitmap: CGImage?
        if (2...8).contains(orientation) {
            // Bake EXIF rotation/mirroring into the pixels at full resolution.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height)
            ]
            bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        } else {
            bitmap = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        var dpi: CGSize?
        if let x = properties[kCGImagePropertyDPIWidth] as? Double,
           let y = properties[kCGImagePropertyDPIHeight] as? Double {
            dpi = (5...8).contains(orientation) ? CGSize(width: y, height: x) : CGSize(width: x, height: y)
        }
        guard let bitmap, let png = StillFormat.pngData(bitmap, dpi: dpi),
              png.count <= HistoryStore.pngLimit else { return nil }
        return png
    }

    @discardableResult
    func write(_ content: ClipContent, ifUnchangedSince generation: Int? = nil,
               retaining lease: RecordingScratch? = nil) -> Bool {
        // Prepare the entire selection before clearing the existing pasteboard.
        // One standard public.file-url item per URL keeps Finder multi-paste intact.
        let items: [NSPasteboardItem]
        switch content {
        case .files(let urls):
            guard FileReferences.encode(urls) != nil, FileReferences.available(urls) else {
                onError?("找不到原文件或无法访问，剪贴板内容未更改。")
                return false
            }
            items = urls.compactMap { url in
                let item = NSPasteboardItem()
                return item.setString(url.absoluteString, forType: .fileURL) ? item : nil
            }
            guard items.count == urls.count else {
                onError?("无法准备要复制的文件。")
                return false
            }
        case .text(let value):
            let item = NSPasteboardItem()
            items = item.setString(value, forType: .string) ? [item] : []
        case .image(let png):
            let item = NSPasteboardItem()
            items = item.setData(png, forType: .png) ? [item] : []
        }
        guard !items.isEmpty,
              items.allSatisfy({ $0.setString(Self.internalMarker, forType: Self.internalType) }) else {
            onError?("无法准备要复制的内容。")
            return false
        }
        if let generation, board.changeCount != generation { return false }
        pending?.cancel()
        plainSwap = nil
        if case .files = content {
            // File paths only make sense on this Mac. Keep them off Universal Clipboard.
            let cleared = board.prepareLocalWrite()
            guard cleared >= 0, board.changeCount == cleared else { pasteChanged(); return false }
        } else {
            board.clearContents()
        }
        let written = board.writeObjects(items)
        seen = board.changeCount
        releaseFile()
        if written, case .files(let urls) = content, urls.count == 1 {
            rememberFile(urls[0], lease: lease)
        }
        if written { imports.removeAll() }
        else { onError?("未能写入系统剪贴板，请重试。") }
        return written
    }

    func clear() {
        pending?.cancel()
        plainSwap = nil
        imports.removeAll()
        seen = board.clearContents()
        releaseFile()
    }

    private func rememberFile(_ url: URL, lease: RecordingScratch?) {
        copiedFile = (url, seen, lease)
        // A manual copy works even when history is disabled. In that case
        // no monitor polls the board and no durable history file exists.
        guard lease != nil else { return }
        checkLease = Task { [weak self, seen] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard self?.copiedFile?.generation == seen else { return }
                if self?.board.changeCount != seen {
                    self?.releaseFile()
                    return
                }
            }
        }
    }

    private func releaseFile() {
        copiedFile = nil
        checkLease?.cancel()
        checkLease = nil
    }

    func rememberTarget(captureFocus: Bool = true) -> String? {
        pending?.cancel()
        target = captureFocus ? destination() : nil
        restoreFormatting()
        // A user may open the panel immediately after copying, before the
        // next timer tick. Import that change while the source is still front.
        poll()
        return target?.name
    }

    var canPasteConfirmedText: Bool { target?.hasConfirmedFocus == true }

    /// Explicit text transformations defer the write until the original field,
    /// selection and clipboard generation are confirmed a second time.
    func pasteConfirmedText(_ text: String, valid: @escaping () -> Bool, fallback: @escaping () -> Void) {
        let original = target
        target = nil
        let generation = board.changeCount
        guard let original, original.hasConfirmedFocus, valid(), original.restore() else { fallback(); return }
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            let sent = original.sendIfFocused {
                valid() && self.write(.text(text), ifUnchangedSince: generation)
            }
            if !sent { fallback() }
        }
    }

    func paste(_ content: ClipContent, fallback: @escaping () -> Void) {
        let original = target
        target = nil
        guard write(content) else { return }
        sendOnce(to: original, count: seen, marker: Self.internalMarker, fallback: fallback)
    }

    /// A direct user command, independent of the current history selection.
    /// Only use a native text representation. Do not render HTML, RTF or attachments.
    func pastePlainText(fallback: @escaping () -> Void) {
        pending?.cancel()
        target = nil
        let prior = plainSwap
        plainSwap = nil
        // A rejected repeat must not strand a previous temporary text-only
        // representation. Restore only if its marker and generation still match.
        var scheduled = false
        defer {
            if !scheduled, let prior {
                plainSwap = prior
                restoreFormatting()
            }
        }
        let count = board.changeCount
        let original = destination()
        if let note = accessNote { onError?(note); return }
        guard !isExcluded(lastForeground?.bundleID), !isExcluded(foreground()?.bundleID) else {
            onError?("当前应用或复制来源已排除，已取消纯文本粘贴。")
            return
        }
        let boardTypes = board.boardTypes
        guard Self.blockedPlainTypes.isDisjoint(with: boardTypes),
              let items = board.pasteboardItems, items.count == 1, let item = items.first,
              !boardTypes.contains(.sourceApp) || item.types.contains(.sourceApp),
              Self.blockedPlainTypes.isDisjoint(with: item.types),
              item.types.contains(.string) || item.types.contains(.URL),
              !item.types.contains(where: { UTType($0.rawValue)?.conforms(to: .image) == true }),
              !item.types.contains(.sourceApp) || !isExcluded(item.string(forType: .sourceApp)),
              !item.types.contains(.URL) || item.string(forType: .URL)?.lowercased().hasPrefix("file:") == false,
              let text = item.string(forType: .string) ?? item.string(forType: .URL),
              !text.isEmpty, !text.utf8.contains(0) else {
            onError?("剪贴板中没有可安全粘贴的文字。")
            return
        }
        guard text.utf8.count <= HistoryStore.textLimit else {
            onError?("文字超过 2 MiB，已取消纯文本粘贴。")
            return
        }
        // Capture a fresh copy before the next 250 ms tick. Unlike an ordinary
        // history write, swapping representations must preserve the import FIFO.
        poll()
        guard board.changeCount == count else { pasteChanged(); return }
        if let note = accessNote { onError?(note); return }
        if let prior, prior.generation == count, item.string(forType: Self.internalType) == prior.marker {
            plainSwap = prior
            scheduled = true
            sendOnce(to: original, count: count, marker: prior.marker, fallback: fallback)
            return
        }
        if item.types.allSatisfy({ $0 == .string || $0 == Self.internalType || $0 == .sourceApp }) {
            // No need to change an already plain clipboard.
            sendOnce(to: original, count: count, marker: nil, fallback: fallback)
            return
        }
        let marker = UUID().uuidString
        let plain = NSPasteboardItem()
        guard plain.setString(text, forType: .string), plain.setString(marker, forType: Self.internalType),
              let backup = Self.snapshot(item) else {
            onError?("无法安全保留原有格式，已取消纯文本粘贴。")
            return
        }
        if let note = accessNote { onError?(note); return }
        guard board.changeCount == count else { pasteChanged(); return }
        guard let written = replaceLocally(plain, rollback: backup) else { return }
        guard unchanged(written, marker: marker) else { pasteChanged(); return }
        plainSwap = PlainSwap(original: backup, text: text, marker: marker, generation: written)
        scheduled = true
        sendOnce(to: original, count: written, marker: marker, fallback: fallback)
    }

    private static func snapshot(_ item: NSPasteboardItem) -> NSPasteboardItem? {
        var remaining = 16 * 1_024 * 1_024
        let backup = NSPasteboardItem()
        for type in item.types {
            guard let data = item.data(forType: type), data.count <= remaining,
                  backup.setData(data, forType: type) else { return nil }
            remaining -= data.count
        }
        return backup
    }

    private func replaceLocally(_ item: NSPasteboardItem, rollback: NSPasteboardItem) -> Int? {
        let cleared = board.prepareLocalWrite()
        guard cleared >= 0, board.changeCount == cleared else { pasteChanged(); return nil }
        guard board.writeObjects([item]) else {
            // Never roll back over someone else's copy, even on a failed write.
            if board.changeCount == cleared, board.writeObjects([rollback]) { seen = board.changeCount }
            onError?("未能更新系统剪贴板，请检查当前内容。")
            return nil
        }
        seen = board.changeCount
        return seen
    }

    private func unchanged(_ count: Int, marker: String?) -> Bool {
        guard board.changeCount == count else { return false }
        guard let marker else { return true }
        return board.pasteboardItems?.first?.string(forType: Self.internalType) == marker &&
            board.changeCount == count
    }

    private func pasteChanged() { onError?("剪贴板内容已变化，已取消直接粘贴。") }

    private func restoreFormatting() {
        guard let swap = plainSwap else { return }
        plainSwap = nil
        let plain = NSPasteboardItem()
        guard plain.setString(swap.text, forType: .string), plain.setString(swap.marker, forType: Self.internalType),
              accessNote == nil, unchanged(swap.generation, marker: swap.marker) else { return }
        _ = replaceLocally(swap.original, rollback: plain)
    }

    private func sendOnce(to original: ClipboardPasteTarget?, count: Int, marker: String?,
                          fallback: @escaping () -> Void) {
        guard let original, original.restore() else {
            plainSwap = nil
            if unchanged(count, marker: marker) { fallback() } else { pasteChanged() }
            return
        }
        pending = Task { @MainActor [weak self] in
            // Wait for one activation, never issue a second paste attempt.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if marker != Self.internalMarker, let note = self.accessNote {
                self.plainSwap = nil
                self.onError?(note)
                return
            }
            let sent = original.sendIfFocused {
                !Task.isCancelled && self.unchanged(count, marker: marker)
            }
            guard !Task.isCancelled else { return }
            if !sent {
                self.plainSwap = nil // Keep plain text available for a manual ⌘V.
                if self.unchanged(count, marker: marker) { fallback() } else { self.pasteChanged() }
            } else if self.plainSwap != nil {
                // AppKit posts asynchronously. Give the destination time to read.
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
                guard !Task.isCancelled else { return }
                self.restoreFormatting()
            }
        }
    }
}
