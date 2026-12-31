import Foundation

/// One floating recording owns at most one history entry. The system
/// pasteboard is opt-in and continues to follow edits only while unchanged.
@MainActor
final class RecordingClipboard {
    private struct Selection {
        let clip: RecordingClip
        let range: ClosedRange<TimeInterval>
        let frameEdit: RecordingFrameEdit
        let source: RecordingScratch
    }

    private weak var owner: AppController?
    private let eligible: Bool
    private let preparesDrag: Bool
    private var selection: Selection?
    private var history: (id: UUID, url: URL, managed: Bool)?
    private var current: (url: URL, lease: RecordingScratch?)?
    private var copyRequest: Int?
    private var rendering: Task<Void, Never>?
    private var retired = false
    var onPublished: ((URL, ClipRecord?) -> Void)?

    // A restored preview adopts the exact published revision. Do not run
    // publish(), promote history, render a new file, or write the pasteboard.
    func reuse(_ source: RecordingScratch, record: ClipRecord?) {
        if let record {
            history = (record.id, source.url, owner?.store.ownsRecording(record.id) == true)
        }
        current = (source.url, source)
    }

    init(owner: AppController, excluded: Bool, preparesDrag: Bool = false) {
        self.owner = owner
        self.preparesDrag = preparesDrag
        eligible = owner.prefs.recording && !excluded
    }

    var isUpdating: Bool { rendering != nil }
    var writingHistory: Bool { isUpdating && shouldRecord }
    // An explicit deletion must stay deleted. A stale private revision
    // removed by our own failed render, however, leaves no backing file.
    private var removedStaleHistory = false
    var needsOriginalLease: Bool { history == nil || removedStaleHistory }

    // History files can be removed or replaced while the receiver is reading.
    // Retain the exact scratch file we exported for this revision instead.
    // During rendering, current can still be an older, unredacted version.
    var dragSource: RecordingScratch? {
        guard !retired, !isUpdating else { return nil }
        return current?.lease
    }

    var hasHistory: Bool {
        guard let history, let owner, owner.store.accessible(history.id) else { return false }
        if !history.managed { return FileManager.default.fileExists(atPath: history.url.path) }
        guard let item = owner.store.records.first(where: { $0.id == history.id }) else { return false }
        return owner.store.managedRecordingURL(for: item) == history.url
    }

    // A previous revision can still be readable during a render or after
    // a failed publish. Only the file backing the current edit counts.
    var currentInHistory: Bool {
        guard !isUpdating, let history, current?.url == history.url else { return false }
        return hasHistory
    }

    // Keep an existing entry in sync, like still-image edits. A deleted
    // entry keeps its ID here so no later edit or save can recreate it.
    private var shouldRecord: Bool {
        if history != nil { return hasHistory }
        return eligible && owner?.prefs.recording == true
    }

    private var previousCopy: Int? {
        guard let current else { return nil }
        return owner?.clipboard.copyGeneration(for: current.url)
    }

    func update(clip: RecordingClip, range: ClosedRange<TimeInterval>, frameEdit: RecordingFrameEdit,
                source: RecordingScratch) {
        guard !retired, owner != nil else { return }
        rendering?.cancel()
        rendering = nil
        // Keep only the previous clipboard URL for change-count checks.
        // Existing drags hold their own leases, independent of this revision.
        current?.lease = nil
        selection = Selection(clip: clip, range: range, frameEdit: frameEdit, source: source)
        prepare(record: shouldRecord)
    }

    func copy() {
        guard !retired, let owner else { return }
        copyRequest = owner.clipboard.changeCount
        guard !isUpdating else {
            owner.toast("正在准备录制文件…")
            return
        }
        if let current, (current.url != history?.url || hasHistory),
           FileManager.default.fileExists(atPath: current.url.path) {
            write(current.url, lease: current.lease)
        } else if let lease = current?.lease, FileManager.default.isReadableFile(atPath: lease.url.path) {
            write(lease.url, lease: lease)
            current = (lease.url, lease)
        } else {
            prepare(record: false)
        }
    }

    func saved(to url: URL) {
        guard !retired else { return }
        rendering?.cancel()
        rendering = nil
        publish(url, lease: nil, record: shouldRecord)
    }

    func retire() {
        retired = true
        selection = nil
        // A confirmed edit or manual copy must finish even after dismissal.
        // The running task retains its own source lease, never the controller.
        if !isUpdating { current = nil }
    }

    func waitForUpdate() async {
        while let rendering { await rendering.value }
    }

    private func prepare(record: Bool) {
        guard let selection else { return }
        if selection.range == selection.clip.fullRange, selection.frameEdit.isIdentity {
            publish(selection.source.url, lease: selection.source, record: record)
            return
        }
        guard preparesDrag || record || previousCopy != nil || copyRequest != nil else {
            // A clipboard-only private recording can defer export until Copy.
            // A draggable preview needs a ready-to-read file at mouse-down.
            current = nil
            return
        }
        if hasHistory || previousCopy != nil {
            owner?.toast("正在更新录制，完成前剪贴板中仍是旧版。")
        }
        owner?.pendingRecordingUpdates += 1
        rendering = Task { [self] in
            defer {
                owner?.pendingRecordingUpdates -= 1
                withExtendedLifetime(selection.source) {}
                if !Task.isCancelled {
                    rendering = nil
                    if retired { current = nil }
                }
            }
            do {
                try Task.checkCancellation()
                let file = try RecordingScratch(format: selection.clip.format)
                try await selection.clip.export(range: selection.range, frameEdit: selection.frameEdit, to: file.url)
                guard !Task.isCancelled else { return }
                publish(file.url, lease: file, record: record)
            } catch {
                guard !Task.isCancelled else { return }
                current = nil
                copyRequest = nil
                reportFailure(record ? "无法更新剪贴板中的录制。" : "无法导出编辑后的录制，请尝试另存为。")
            }
        }
    }

    private func publish(_ url: URL, lease: RecordingScratch?, record: Bool) {
        guard let owner else { return }
        var destination = url
        var failed = false
        if record && shouldRecord {
            if let entry = owner.store.addRecording(at: url, replacing: history?.id, saved: lease == nil,
                                                    preserving: owner.protectedEditorRecord) {
                history = (entry.id, entry.url, lease != nil)
                destination = entry.url
            } else {
                failed = true
            }
        }
        write(destination, lease: lease)
        current = (destination, lease)
        if !failed && (lease == nil || destination != lease?.url) {
            onPublished?(destination, history.flatMap { owner.store.record($0.id) })
        }
        if failed && (history != nil || owner.store.onError == nil) {
            reportFailure("录制未写入剪贴板历史。")
        }
    }

    private func write(_ url: URL, lease: RecordingScratch?) {
        guard let owner, let generation = copyRequest ?? previousCopy else { return }
        let requested = copyRequest != nil
        copyRequest = nil
        guard generation == owner.clipboard.changeCount else {
            if requested { owner.toast("剪贴板已有新内容，已取消本次复制。") }
            return
        }
        let temporary = lease?.url == url ? lease : nil
        if owner.clipboard.write(.files([url]), ifUnchangedSince: generation, retaining: temporary), requested {
            owner.toast("已复制 \(url.pathExtension.uppercased()) 文件")
        }
    }

    private func reportFailure(_ message: String) {
        guard let owner else { return }
        var warning = message
        if let history, history.managed, hasHistory {
            // A stale copy may expose pixels the user deliberately removed.
            // Never remove a saved destination, or any path ourselves.
            owner.store.delete(history.id)
            removedStaleHistory = !hasHistory
            warning += !removedStaleHistory ? "历史中仍有旧版，请手动删除。" : "已移除历史中的旧版。"
        }
        owner.toast(warning, warning: true)
    }
}
