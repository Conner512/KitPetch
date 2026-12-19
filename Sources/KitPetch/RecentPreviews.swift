import AppKit
import Darwin
import SwiftUI

/// Only files produced by this capture session can enter the picker. A new
/// file at an old path must not inherit the old thumbnail or commands.
struct PreviewFile: Equatable, Sendable {
    let url: URL
    private let identity: dev_t
    private let inode: ino_t
    private let length: off_t
    private let seconds: Int
    private let nanoseconds: Int

    init?(_ url: URL) {
        guard url.isFileURL else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        self.url = url
        identity = info.st_dev
        inode = info.st_ino
        length = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }

    var current: Bool { PreviewFile(url) == self }
}

/// The ledger holds references, never a preview window, draft, clip, full
/// raster or scratch lease. A dismissed unsaved private capture stays gone.
@MainActor
final class RecentPreviews {
    struct Item: Identifiable {
        let id = UUID() // changes when an edit replaces this revision
        let reference: ShotReference
        let record: ClipRecord?
        let file: PreviewFile?
        let savedImage: PreviewAttachment.SavedImage?
        let format: RecordingFormat?
        let contentRect: CGRect?

        @MainActor func valid(in store: HistoryStore) -> Bool {
            if let record, !store.isCurrentAndAccessible(record) { return false }
            if let file {
                if let record, store.ownsRecording(record.id), store.managedRecordingURL(for: record) != file.url { return false }
                return file.current
            }
            return record?.isImage == true
        }

        @MainActor func thumbnail(in store: HistoryStore) async -> NSImage? {
            guard valid(in: store) else { return nil }
            if format == nil, let record { return await store.loadThumbnail(record.id) }
            guard let file else { return nil }
            let image = await Self.poster(file.url, format: format)
            guard let image, !Task.isCancelled, valid(in: store) else { return nil }
            return NSImage(cgImage: image, size: .zero)
        }

        private static func poster(_ url: URL, format: RecordingFormat?) async -> CGImage? {
            if let format, format != .gif {
                guard let clip = try? await RecordingClip.load(url: url, format: format), clip.hasPoster else { return nil }
                return clip.poster
            }
            guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 512, kCGImageSourceShouldCacheImmediately: true]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        func readSavedImage() async -> CGImage? {
            guard let url = savedImage?.current, !Task.isCancelled,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    private var items: [Item] = []
    private var popup: RecentPreviewPanel?
    private var pending: Task<Void, Never>?

    func remember(_ reference: ShotReference, record: ClipRecord?, saved: PreviewAttachment.SavedImage? = nil,
                  contentRect: CGRect? = nil, movie: URL? = nil) {
        forget(reference)
        guard !reference.excluded else { return }
        let file = (movie ?? (record == nil ? saved?.url : nil)).flatMap(PreviewFile.init)
        let format = movie.flatMap { RecordingFormat(rawValue: $0.pathExtension.lowercased()) }
        guard movie == nil ? (record?.isImage == true || file != nil) : (file != nil && format != nil) else { return }
        let item = Item(reference: reference, record: record, file: file, savedImage: saved,
                        format: format, contentRect: contentRect)
        if let file { items.removeAll { $0.file?.url == file.url } }
        items.insert(item, at: items.firstIndex { $0.reference.capturedAt <= reference.capturedAt } ?? items.count)
        // Permit backfilling after deletion and expiration without traversing
        // an unbounded history or admitting unrelated clipboard files.
        if items.count > 20 { items.removeLast() }
    }

    func forget(_ reference: ShotReference) {
        items.removeAll { $0.reference.sessionID == reference.sessionID || $0.record?.id == reference.pinID }
    }

    func invalidateRecords(unless valid: (ClipRecord) -> Bool) {
        let previous = items.count
        items.removeAll { $0.record.map { !valid($0) } ?? false }
        if items.count != previous { dismiss() }
    }

    func choices(for app: AppController) -> [Item] {
        let visible = Set(app.panels.previewIDs)
        return Array(items.lazy.filter {
            !visible.contains($0.reference.sessionID) && $0.reference.pinID != app.editorReference?.pinID &&
                $0.valid(in: app.store)
        }.prefix(5))
    }

    enum Choice: Equatable {
        case first(Int)
        case only(UUID)
        case cancel

        func selected(from items: [Item]) -> [Item] {
            switch self {
            case .first(let count): return Array(items.prefix(max(0, min(count, 5))))
            case .only(let id): return items.filter { $0.id == id }
            case .cancel: return []
            }
        }
    }

    func dismiss() {
        pending?.cancel()
        pending = nil
        let panel = popup
        popup = nil
        panel?.choose = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
    }

    func show(on screen: NSScreen, for app: AppController) {
        if popup != nil { dismiss(); return }
        dismiss()
        let options = choices(for: app)
        let panel = RecentPreviewPanel(options: options, store: app.store, on: screen)
        panel.choose = { [weak self, weak app] choice in
            guard let self, let app else { return }
            dismiss()
            let chosen = choice.selected(from: options)
            guard !chosen.isEmpty else { return }
            pending = Task { [weak self, weak app] in
                if let app { await self?.restore(chosen, in: app) }
            }
        }
        popup = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func restore(_ selected: [Item], in app: AppController) async {
        func canRestore(_ item: Item) -> Bool {
            !Task.isCancelled && !app.isCapturing && app.panels.canRestorePreview && items.contains { $0.id == item.id }
                && !app.panels.previewIDs.contains(item.reference.sessionID)
                && app.editorReference?.pinID != item.reference.pinID && item.valid(in: app.store)
        }
        for item in selected.prefix(5) where canRestore(item) {
            if let format = item.format, let file = item.file {
                guard let clip = try? await RecordingClip.load(url: file.url, format: format), canRestore(item) else { continue }
                app.restoreRecording(clip, item: item)
            } else {
                let pixels: CGImage?
                if let record = item.record { pixels = await app.store.loadPreviewPixels(record) }
                else { pixels = await item.readSavedImage() }
                guard let pixels, canRestore(item) else { continue }
                let image = StillFormat.image(pixels, logicalSize: CGSize(width: pixels.width, height: pixels.height))
                app.presentShot(image, reference: item.reference, outcome: CaptureOutcome(copyStatus: nil, saved: true),
                                on: app.screen, saved: item.savedImage, restoring: item)
            }
        }
    }
}

extension AppController {
    func showRecentPreviews() {
        guard !isCapturing, panels.canRestorePreview, presentationDepth == 0, let screen else { return }
        closeHistory(animated: false)
        panels.recent.show(on: screen, for: self)
    }
}

/// Use the same geometry when laying out the panel and rendering previews.
/// Fit all five in a single row, including on a smaller secondary display.
enum RecentPreviewLayout {
    static let inset: CGFloat = 18
    static let spacing: CGFloat = 12
    static let tileWidth: CGFloat = 208

    static func frame(for count: Int, in visible: CGRect) -> CGRect {
        let area = visible.insetBy(dx: 12, dy: 12)
        let slots = CGFloat(max(1, min(count, 5)))
        let ideal = slots * tileWidth + (slots - 1) * spacing + 2 * inset
        let width = min(area.width, max(352, ideal))
        let available = (width - 2 * inset - (slots - 1) * spacing) / slots
        let height = min(area.height, count == 0 ? 168 : (126 + min(tileWidth, available) * 0.625).rounded(.up))
        return CGRect(x: (area.midX - width / 2).rounded(), y: (area.midY - height / 2).rounded(),
                      width: width, height: height)
    }
}

@MainActor
final class RecentPreviewPanel: NSPanel {
    var choose: ((RecentPreviews.Choice) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(options: [RecentPreviews.Item], store: HistoryStore, on screen: NSScreen) {
        let frame = RecentPreviewLayout.frame(for: options.count, in: screen.visibleFrame)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        let host = NSHostingView(rootView: RecentPreviewPicker(options: options, store: store) { [weak self] choice in
            self?.choose?(choice)
        })
        host.sizingOptions = []
        contentView = host
    }

    static func choice(for event: NSEvent, focused: Bool) -> RecentPreviews.Choice? {
        guard focused, event.type == .keyDown, !event.isARepeat,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) else { return nil }
        if event.keyCode == 53 { return .cancel }
        guard let key = event.charactersIgnoringModifiers, let n = Int(key), (1...5).contains(n) else { return nil }
        return .first(n)
    }

    override func sendEvent(_ event: NSEvent) {
        if let choice = Self.choice(for: event, focused: isKeyWindow) { choose?(choice); return }
        super.sendEvent(event)
    }

    override func resignKey() {
        super.resignKey()
        choose?(.cancel)
    }
}

struct RecentPreviewPicker: View {
    let options: [RecentPreviews.Item]
    let store: HistoryStore
    let choose: (RecentPreviews.Choice) -> Void

    var body: some View {
        VStack(spacing: RecentPreviewLayout.spacing) {
            HStack {
                Text("恢复预览").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button { choose(.cancel) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(KP.muted)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("关闭")
            }
            if options.isEmpty {
                Label("暂无可恢复的预览", systemImage: "photo.on.rectangle").foregroundStyle(KP.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: RecentPreviewLayout.spacing) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { index, item in
                        RecentPreviewTile(item: item, index: index + 1, store: store) { choose(.only(item.id)) }
                    }
                }.frame(maxHeight: .infinity)
                Text(options.count == 1 ? "按 1 或点缩略图恢复预览" : "按 1–5 恢复最近几项，点缩略图只恢复该项")
                    .font(.system(size: 13)).foregroundStyle(KP.muted)
            }
        }
        .padding(.horizontal, RecentPreviewLayout.inset)
        .padding(.vertical, 16)
        .background(KPGlass(radius: 22))
    }
}

private struct RecentPreviewTile: View {
    let item: RecentPreviews.Item
    let index: Int
    let store: HistoryStore
    let select: () -> Void
    @ViewState private var thumbnail: NSImage?
    @ViewState private var hovered = false

    var body: some View {
        let kind = item.format?.title ?? "截图"
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: select) {
            VStack(spacing: 8) {
                shape.fill(KP.canvas)
                    .overlay {
                        if let thumbnail {
                            Image(nsImage: thumbnail).resizable().interpolation(.high).scaledToFit()
                        } else {
                            Image(systemName: item.format == nil ? "photo" : "film")
                                .font(.title2).foregroundStyle(KP.muted)
                        }
                    }
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(hovered ? KP.accent : KP.line, lineWidth: hovered ? 2 : 1))
                HStack(spacing: 7) {
                    Text("\(index)").monospacedDigit().fontWeight(.semibold)
                        .foregroundStyle(hovered ? KP.accent : .primary)
                    Text(kind).foregroundStyle(KP.muted)
                }.font(.system(size: 14)).lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: 256).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel("仅恢复第 \(index) 项，\(kind)")
        .task(id: item.id) { thumbnail = await item.thumbnail(in: store) }
    }
}
