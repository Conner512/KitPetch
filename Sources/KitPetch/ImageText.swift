import AppKit
import ImageIO

typealias RecognizePixels = @Sendable (CGImage) async throws -> String

/// The foreground action has no link to screenshot export or to ClipRecord.
/// A request is allowed to write once, to its original pasteboard generation.
@MainActor final class ScreenTextSession {
    private var work: Task<Void, Never>?
    private var request = UUID()
    private let recognize: RecognizePixels
    var active: Bool { work != nil }

    init(recognize: @escaping RecognizePixels = { try await TextRecognizer.recognize($0) }) {
        self.recognize = recognize
    }

    func cancel() {
        request = UUID()
        work?.cancel()
        work = nil
    }

    func read(_ image: CGImage, generation: Int, clipboard: ClipboardService,
              notify: @escaping (String, Bool) -> Void) {
        cancel()
        let id = request
        work = Task(priority: .userInitiated) { [weak self, recognize] in
            let result = try? await recognize(image)
            guard let self, !Task.isCancelled, request == id else { return }
            work = nil
            guard let result else { notify("取字失败，剪贴板未更改", true); return }
            guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                notify("没有识别到文字", false)
                return
            }
            guard generation >= 0, clipboard.changeCount == generation else {
                notify("已有新的复制内容，未覆盖剪贴板", false)
                return
            }
            if clipboard.write(.text(result), ifUnchangedSince: generation) {
                notify("文字已复制", false)
            } else if clipboard.changeCount != generation {
                notify("未能复制识别文字", true)
            }
        }
    }
}

/// Only images already accepted by HistoryStore may enter this queue.
/// Keep derived text in RAM, keyed by the complete record including its
/// revision. An edit, deletion or expiration invalidates old work.
@MainActor final class HistoryImageText {
    private(set) var results: [ClipRecord: String] = [:]
    var onChange: (() -> Void)?
    private var enabled = false
    private var exclusions = Set<String>()
    private var known: Set<ClipRecord> = []
    private var queue: [ClipRecord] = []
    private var active: ClipRecord?
    private var worker: Task<Void, Never>?
    private var finished: [ClipRecord] = []
    private let recognize: RecognizePixels

    init(recognize: @escaping RecognizePixels = { try await TextRecognizer.recognize($0) }) {
        self.recognize = recognize
    }

    func configure(store: HistoryStore, enabled: Bool, excludedSources: Set<String>) {
        self.enabled = enabled
        exclusions = Set(excludedSources.map { $0.lowercased() })
        reset()
        // Previously retained images load lazily as their cards appear.
        known = Set(store.records.filter(\.isImage))
    }

    func reset() {
        worker?.cancel()
        worker = nil
        active = nil
        queue.removeAll()
        known.removeAll()
        finished.removeAll()
        results.removeAll()
        onChange?()
    }

    private func allowed(_ record: ClipRecord, in store: HistoryStore) -> Bool {
        guard enabled, record.isImage, store.isCurrentAndAccessible(record) else { return false }
        let source = record.source.lowercased()
        let prefix = "前台 · "
        let name = source.hasPrefix(prefix) ? String(source.dropFirst(prefix.count)) : source
        return !exclusions.contains(name)
    }

    func sync(with store: HistoryStore) {
        guard enabled else { return }
        let rows = store.records.filter(\.isImage)
        let fresh = rows.filter { !known.contains($0) }
        known = Set(rows)
        if let active, !allowed(active, in: store) {
            worker?.cancel()
            worker = nil
            self.active = nil
        }
        queue.removeAll { !allowed($0, in: store) }
        finished.removeAll { !allowed($0, in: store) }
        let before = results.count
        results = results.filter { allowed($0.key, in: store) }
        if before != results.count { onChange?() }
        for item in fresh { request(item, in: store) }
        schedule(store)
    }

    func request(_ item: ClipRecord, in store: HistoryStore) {
        guard allowed(item, in: store), item != active, !queue.contains(item),
              !finished.contains(item) else { return }
        queue.append(item)
        schedule(store)
    }

    private func schedule(_ store: HistoryStore) {
        guard enabled, worker == nil else { return }
        while !queue.isEmpty {
            let item = queue.removeFirst()
            guard allowed(item, in: store), case .image(let bytes) = store.content(item.id) else { continue }
            active = item
            worker = Task(priority: .utility) { [weak self, weak store, recognize] in
                let value = try? await Self.decode(bytes, using: recognize)
                guard !Task.isCancelled, let self, let store, self.active == item else { return }
                self.active = nil
                self.worker = nil
                if self.allowed(item, in: store) {
                    self.finished.append(item)
                    let before = self.results.count
                    if self.finished.count > 128 { self.results.removeValue(forKey: self.finished.removeFirst()) }
                    if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       value.utf8.count <= HistoryStore.textLimit {
                        self.results[item] = value
                    }
                    if before != self.results.count || self.results[item] != nil { self.onChange?() }
                }
                self.schedule(store)
            }
            break
        }
    }

    nonisolated private static func decode(_ data: Data, using recognize: RecognizePixels) async throws -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        return try await recognize(cg)
    }
}

extension AppController {
    func configureImageText() {
        var blocked = prefs.excluded
        // Older history rows contain the displayed source name, not the app ID.
        for id in prefs.excluded {
            blocked.insert(ClipboardSource.displayLabel(id))
            let url = preferredExclusionURLs[id.lowercased()] ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            guard let url else { continue }
            blocked.insert(url.deletingPathExtension().lastPathComponent)
            blocked.insert((FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension)
        }
        if let id = Bundle.main.bundleIdentifier, blocked.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
            blocked.insert("KitPetch")
        }
        imageText.configure(store: store, enabled: prefs.recognizeImages && prefs.recording, excludedSources: blocked)
    }

    func useRecognizedText(_ item: ClipRecord, paste: Bool) {
        guard item.isImage, prefs.recognizeImages, prefs.recording,
              store.isCurrentAndAccessible(item), let text = imageText.results[item] else { return }
        if !paste {
            if clipboard.write(.text(text)) { closeHistory(); toast("文字已复制") }
            return
        }
        guard prefs.pasteDestination == .activeApp, historyTarget != nil, clipboard.canPasteConfirmedText else {
            refreshPanel()
            toast("无法确认原输入框，请点「复制文字」", warning: true)
            return
        }
        closeHistory()
        clipboard.pasteConfirmedText(text, valid: { [weak self] in
            guard let self else { return false }
            return self.store.isCurrentAndAccessible(item) && self.imageText.results[item] == text
        }) { [weak self] in
            self?.toast("未能安全粘贴，请在剪贴板中点「复制文字」", warning: true)
        }
    }

    @objc func cancelScreenText() {
        keys.setScreenTextCancel(nil)
        if screenText.active {
            screenText.cancel()
            toast("已取消取字")
        }
    }

    func captureScreenText() {
        keys.setScreenTextCancel(nil)
        screenText.cancel()
        closeHistory(animated: false)
        toastPanel?.orderOut(nil)
        guard ensureCaptureAccess() else { return }
        let generation = clipboard.changeCount
        isCapturing = true
        panels.suspendForCapture()
        captureService.capture(.screenText) { [weak self] result, _, error in
            guard let self else { return }
            self.isCapturing = false
            self.panels.finishCapture()
            if let error { self.toast(error, warning: true); return }
            guard let result else { return }
            guard let cg = StillFormat.pixels(of: result) else { self.toast("无法读取选区", warning: true); return }
            self.screenText.read(cg, generation: generation, clipboard: self.clipboard) { [weak self] message, warning in
                self?.keys.setScreenTextCancel(nil)
                self?.toast(message, warning: warning)
            }
            let bound = self.keys.setScreenTextCancel { [weak self] in self?.cancelScreenText() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.screenText.active, !self.isCapturing else { return }
                self.toast(bound ? "正在取字 · Esc 取消" : "正在取字 · 可从菜单栏取消")
            }
        }
    }
}
