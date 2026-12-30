import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Keep the encoder's working file private. It has no path in the user's
/// output folder. Playback, thumbnail and export tasks hold this lease.
final class RecordingScratch: Sendable {
    let format: RecordingFormat
    let url: URL
    private let directory: URL?
    var isBorrowed: Bool { directory == nil }

    /// A borrowed recording is owned by history or by the user. Restoration
    /// must never delete its parent directory or create a second media file.
    init(borrowing url: URL, format: RecordingFormat) {
        self.format = format
        self.url = url
        directory = nil
    }

    init(format: RecordingFormat, base: URL = FileManager.default.temporaryDirectory) throws {
        self.format = format
        let directory = base.appendingPathComponent("KitPetch-Draft-" + UUID().uuidString, isDirectory: true)
        self.directory = directory
        url = directory.appendingPathComponent("Capture").appendingPathExtension(format.rawValue)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { if let directory { try? FileManager.default.removeItem(at: directory) } }
}

struct RecordingInfo: Equatable {
    enum Phase { case preparing, ready, exporting, originalOnly }
    let format: RecordingFormat
    let duration: TimeInterval
    let phase: Phase

    var label: String {
        switch phase {
        case .preparing: return "生成预览…"
        case .exporting: return "正在导出…"
        case .originalOnly: return "保存原件"
        case .ready:
            let seconds = Int(min(86400, max(0, duration.rounded())))
            let stamp = duration > 0 && duration < 1 ? "<1 秒" : String(format: "%02d:%02d", seconds / 60, seconds % 60)
            return "\(format.title)  \(stamp)"
        }
    }
}

extension AppController {
    /// Keep the pending card until explicit save or dismissal, even if
    /// the user hid automatic *still* previews or paused clipboard history.
    @discardableResult
    func presentRecording(_ file: RecordingScratch, on screen: NSScreen?, elapsed: Int, excluded: Bool = false,
                          skipHistory: Bool = false) -> RecordingDraft {
        let draft = RecordingDraft(owner: self, source: file, elapsed: elapsed, excluded: excluded,
                                   skipHistory: skipHistory)
        showRecording(draft, on: screen, restored: false)
        draft.prepare()
        return draft
    }

    @discardableResult
    func restoreRecording(_ clip: RecordingClip, item: RecentPreviews.Item) -> RecordingDraft {
        let file = RecordingScratch(borrowing: clip.url, format: clip.format)
        let draft = RecordingDraft(owner: self, source: file, elapsed: 0, restoration: item)
        showRecording(draft, on: self.screen, restored: true)
        draft.reopen(clip, record: item.record)
        return draft
    }

    private func showRecording(_ draft: RecordingDraft, on screen: NSScreen?, restored: Bool) {
        panels.previewOnLeft = prefs.previewOnLeft
        panels.preview(draft.placeholder, on: screen, outcome: CaptureOutcome(copyStatus: nil, saved: restored),
                       seconds: prefs.previewSeconds, reference: draft.reference,
                       record: nil, recording: draft, restoring: restored, drag: { [weak draft] in draft?.dragAttachment() }) { [weak draft] action in
            switch action {
            case .edit: draft?.edit()
            case .save: draft?.chooseDestination()
            case .copy: draft?.copyFile()
            case .pin, .compare: break
            }
            return false   // Keep the card until the export has actually succeeded.
        }
    }
}

@MainActor
final class RecordingDraft: NSObject, NSWindowDelegate {
    let reference: ShotReference
    private weak var owner: AppController?
    private var source: RecordingScratch?
    private(set) var info: RecordingInfo
    private(set) var selection: ClosedRange<TimeInterval>?
    private var clip: RecordingClip?
    private(set) var frameEdit: RecordingFrameEdit?
    let recordingClipboard: RecordingClipboard
    private(set) var playback: RecordingPlayback?
    private(set) var editor: NSWindow?
    private var loading: Task<Void, Never>?
    private var posterLoad: Task<Void, Never>?
    private var editWhenReady = false
    private var choosing = false
    var busy: Bool { choosing || info.phase == .exporting }
    var placeholder: NSImage {
        let image = NSImage(size: CapturePreviewLayout.size)
        image.lockFocus()
        NSColor(calibratedWhite: 0.13, alpha: 1).setFill()
        CGRect(origin: .zero, size: image.size).fill()
        image.unlockFocus()
        return image
    }

    private var restoration: RecentPreviews.Item?
    var canReadSource: Bool {
        guard let restoration else { return source != nil }
        guard let owner else { return false }
        return restoration.valid(in: owner.store)
    }

    init(owner: AppController, source: RecordingScratch, elapsed: Int, excluded: Bool = false,
         skipHistory: Bool = false, restoration: RecentPreviews.Item? = nil) {
        let reference = restoration?.reference ?? ShotReference(id: nil)
        self.restoration = restoration
        self.reference = reference
        recordingClipboard = RecordingClipboard(owner: owner, excluded: excluded || skipHistory || restoration != nil, preparesDrag: true)
        self.owner = owner
        self.source = source
        info = RecordingInfo(format: source.format, duration: TimeInterval(elapsed), phase: .preparing)
        super.init()
        guard !excluded else { return }
        recordingClipboard.onPublished = { [weak owner] url, record in
            owner?.panels.recent.remember(reference, record: record, movie: url)
        }
    }

    private func update(_ phase: RecordingInfo.Phase, thumbnail: NSImage? = nil) {
        guard source != nil else { return }
        let duration = selection.map { $0.upperBound - $0.lowerBound } ?? info.duration
        info = RecordingInfo(format: info.format, duration: duration, phase: phase)
        owner?.panels.refreshRecording(self, thumbnail: thumbnail)
    }

    fileprivate func reopen(_ clip: RecordingClip, record: ClipRecord?) {
        guard let source, source.isBorrowed else { return }
        recordingClipboard.reuse(source, record: record)
        activate(clip)
    }

    private func activate(_ clip: RecordingClip) {
        self.clip = clip
        selection = clip.fullRange
        let initial = RecordingFrameEdit(sourceSize: clip.size)
        frameEdit = initial
        playback = RecordingPlayback(clip: clip, range: clip.fullRange, frameEdit: initial)
        update(.ready, thumbnail: clip.hasPoster ? Self.image(clip.poster) : nil)
    }

    func prepare() {
        guard let source, loading == nil else { return }
        loading = Task { [weak self, source] in
            defer { self?.loading = nil }
            do {
                let clip = try await RecordingClip.load(url: source.url, format: source.format)
                guard let self, !Task.isCancelled, self.source === source else { return }
                activate(clip)
                recordingClipboard.update(clip: clip, range: clip.fullRange, frameEdit: RecordingFrameEdit(sourceSize: clip.size), source: source)
                if editWhenReady { edit() }
            } catch {
                guard let self, !Task.isCancelled, self.source === source else { return }
                update(.originalOnly)
                owner?.toast("无法解码预览，可从浮窗保存录制原件。", warning: true)
            }
        }
    }

    func waitForPreparation() async {
        await loading?.value
        await recordingClipboard.waitForUpdate()
    }

    func copyFile() {
        guard !busy, info.phase == .ready, editor == nil, canReadSource else { return }
        recordingClipboard.copy()
    }

    func dragAttachment() -> PreviewAttachment? {
        guard canReadSource, !busy, editor == nil else { return nil }
        guard info.phase == .ready, !recordingClipboard.isUpdating else {
            if info.phase != .originalOnly { owner?.toast("正在准备录制文件，请稍后再拖出。") }
            return nil
        }
        guard let file = recordingClipboard.dragSource, let attachment = PreviewAttachment(recording: file) else {
            owner?.toast("无法拖出当前录制，请尝试另存为。", warning: true)
            return nil
        }
        return attachment
    }

    private static func image(_ pixels: CGImage) -> NSImage {
        StillFormat.image(pixels, logicalSize: CGSize(width: pixels.width, height: pixels.height))
    }

    func edit() {
        guard let owner, let source, canReadSource, !busy, !owner.isCapturing else { return }
        if info.phase == .preparing { editWhenReady = true; return }
        guard let clip, let selection else { chooseDestination(); return }
        // A committed trim replaces the managed file. Only an explicit edit
        // needs an independent source to extend that trim again; restoring,
        // playing and copying the card always borrow the original.
        if let id = restoration?.record?.id, owner.store.ownsRecording(id) {
            playback?.stop()
            update(.preparing)
            loading = Task { [weak self, weak owner] in
                defer { self?.loading = nil }
                do {
                    let file = try await Self.editSource(source)
                    let loaded = try await RecordingClip.load(url: file.url, format: file.format)
                    guard let self, let owner, !Task.isCancelled, self.source === source else { return }
                    guard canReadSource else { owner.panels.closePreview(matching: reference); return }
                    self.source = file
                    restoration = nil
                    activate(loaded)
                    edit()
                } catch {
                    guard let self, !Task.isCancelled, self.source === source else { return }
                    update(.ready)
                    owner?.toast("无法准备录制编辑，请重试。", warning: true)
                }
            }
            return
        }
        if let editor {
            owner.focus(editor)
            editor.orderFrontRegardless()
            editor.attachedSheet?.makeKeyAndOrderFront(nil)
            return
        }
        playback?.stop()
        let window = owner.mainWindow(title: "编辑 \(info.format.title) 录制", width: 900, height: 600,
                                      minimum: CGSize(width: 660, height: 430))
        window.integrateContentWithTitlebar()
        window.delegate = self
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let view = RecordingEditor(clip: clip, range: selection, frameEdit: frameEdit, done: { [weak self] edits in
            self?.commit(edits.range, frameEdit: edits.frameEdit)
        }, save: { [weak self] edits in
            self?.chooseDestination(edits.range, frameEdit: edits.frameEdit)
        }, cancel: { [weak self] in
            guard let self, !self.busy else { return }
            self.editor?.close()
        })
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        window.contentView = host
        editor = window
        update(.ready)
        owner.focus(window)
    }

    private nonisolated static func editSource(_ source: RecordingScratch) async throws -> RecordingScratch {
        try Task.checkCancellation()
        let scratch = try RecordingScratch(format: source.format)
        try FileManager.default.copyItem(at: source.url, to: scratch.url)
        return scratch
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !busy }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === editor else { return }
        editor = nil
        window.contentView = nil
        update(info.phase)
    }

    /// Keep the source so the user can extend the selected range on re-edit.
    /// Never show a discarded leading frame as the thumbnail for a new cut.
    func commit(_ range: ClosedRange<TimeInterval>, frameEdit proposed: RecordingFrameEdit? = nil) {
        guard let clip, let source, !busy, let edit = proposed ?? frameEdit,
              (try? edit.validate(for: clip.size, format: clip.format)) != nil, clip.fullRange.contains(range.lowerBound),
              clip.fullRange.contains(range.upperBound), range.upperBound > range.lowerBound else { return }
        let replacePoster = selection?.lowerBound != range.lowerBound || edit != frameEdit
        if selection != range || edit != frameEdit {
            recordingClipboard.update(clip: clip, range: range, frameEdit: edit, source: source)
        }
        selection = range
        frameEdit = edit
        playback?.stop()
        playback = RecordingPlayback(clip: clip, range: range, frameEdit: edit)
        editor?.close()
        update(.ready, thumbnail: replacePoster ? placeholder : nil)
        guard replacePoster else { return }
        posterLoad?.cancel()
        posterLoad = Task { [weak self, source] in
            defer { withExtendedLifetime(source) {} }
            guard let frame = try? await clip.frame(at: range.lowerBound), !Task.isCancelled, let self,
                  self.source === source, self.selection?.lowerBound == range.lowerBound,
                  self.frameEdit == edit, let preview = edit.croppedPreview(frame) else { return }
            self.update(self.info.phase, thumbnail: Self.image(preview))
        }
    }

    func chooseDestination(_ range: ClosedRange<TimeInterval>? = nil, frameEdit: RecordingFrameEdit? = nil) {
        guard let owner, canReadSource, !busy, info.phase != .preparing, !owner.isCapturing else { return }
        playback?.pause()
        let save = NSSavePanel()
        save.title = "保存 \(info.format.title)"
        let type: UTType
        switch info.format {
        case .gif: type = .gif
        case .mov: type = .quickTimeMovie
        case .mp4: type = .mpeg4Movie
        }
        save.allowedContentTypes = [type]
        save.allowsOtherFileTypes = false
        save.canCreateDirectories = true
        save.isExtensionHidden = false
        let output = AdvancedCapture.fileURL(in: owner.prefs.directory, format: info.format)
        save.directoryURL = output.deletingLastPathComponent()
        save.nameFieldStringValue = output.lastPathComponent
        choosing = true
        let confirmed = owner.runModal { save.runModal() } == .OK
        guard confirmed, let url = save.url, source != nil else {
            choosing = false
            return
        }
        let replace = FileManager.default.fileExists(atPath: url.path)
        let progress = showExportProgress()
        Task { [self] in
            // Keep discard and duplicate saves disabled until this task has
            // the main actor and can synchronously enter the exporting phase.
            choosing = false
            do {
                try await export(to: url, range: range, frameEdit: frameEdit, replacingExisting: replace)
                if let progress { editor?.endSheet(progress) }
                owner.panels.closePreview(matching: reference)
                owner.toast("已保存 \(info.format.title)", reveal: url)
            } catch {
                if let progress { editor?.endSheet(progress) }
                owner.inform("导出失败，录制已保留", error.localizedDescription)
            }
        }
    }

    private func showExportProgress() -> NSPanel? {
        guard let editor else { return nil }
        let sheet = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 250, height: 84),
                            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = NSHostingView(rootView: HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("正在导出 \(info.format.title)…")
        }.frame(width: 250, height: 84))
        editor.beginSheet(sheet)
        return sheet
    }

    func export(to url: URL, range: ClosedRange<TimeInterval>? = nil, frameEdit: RecordingFrameEdit? = nil,
                replacingExisting: Bool = false) async throws {
        guard let source, !busy, info.phase != .preparing else { throw RecordingError("录制尚未就绪。") }
        let previous = info.phase
        update(.exporting)
        defer { update(previous) }
        if let clip {
            try await clip.export(range: range ?? selection ?? clip.fullRange, frameEdit: frameEdit ?? self.frameEdit,
                                  to: url, replacingExisting: replacingExisting)
            recordingClipboard.saved(to: url)
        } else {
            // A decoder error may leave a usable original. Only copy to a new
            // file and never replace a user's good file with an unverified one.
            guard range == nil, url.pathExtension.lowercased() == source.format.rawValue,
                  !FileManager.default.fileExists(atPath: url.path) else {
                throw RecordingError("请为原件选择一个未使用的文件名。")
            }
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: source.url, to: url)
            }.value
        }
    }

    func confirmDismiss(all: Bool, stack: Bool = false) -> Bool {
        guard let owner, !busy else { return false }
        if !all, restoration != nil, !recordingClipboard.isUpdating { return true }
        if !all && recordingClipboard.hasHistory && !recordingClipboard.isUpdating {
            return owner.inform("关闭录制预览？", "仍可从剪贴板历史中查看。历史清理后副本会被删除，需要长期保留请另存为。",
                                button: "关闭预览", secondary: "取消")
        }
        if all || recordingClipboard.isUpdating {
            return owner.inform(stack ? "关闭此叠预览？" : all ? "关闭所有预览？" : "关闭录制预览？",
                                "未保存且未能写入剪贴板历史的录制将无法恢复。",
                                button: "关闭预览", secondary: "取消", destructive: true)
        }
        return owner.inform("丢弃这段录制？",
                            "录制还没有保存，关闭后将无法恢复。",
                            button: "丢弃", secondary: "取消", destructive: true)
    }

    func retire() {
        recordingClipboard.retire()
        loading?.cancel()
        posterLoad?.cancel()
        playback?.stop()
        playback = nil
        source = nil
        clip = nil
        editor?.close()
        editor = nil
    }
}
