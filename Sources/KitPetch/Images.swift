import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension ShotHistory {
    /// Internal writes skip clipboard monitoring. Record a fresh copy once,
    /// and keep a previous record intact when copying again from its preview.
    @MainActor
    func copy(png: Data, reference: inout ShotReference, to clipboard: ClipboardService,
              preferences: Preferences) -> ShotCopyStatus? {
        guard clipboard.write(.image(png)) else { return nil }
        if reference.recordID == nil {
            reference.recordID = commit(reference, png: png, copied: true, recording: preferences.recording)
        }
        return ShotCopyStatus(recordID: reference.recordID, excluded: reference.excluded, preferences: preferences)
    }
}

extension AppController {
    // Captures can run alongside an unfinished edit. Protect its source from
    // quota eviction only while the record is still live.
    var protectedEditorRecord: UUID? {
        guard editorDirty, let id = editorRecord, store.accessible(id) else { return nil }
        return id
    }

    func copySampledColor(_ hex: String, reference: ShotReference, containsExcludedSource: Bool) -> Bool {
        guard reference.recordID.map(store.accessible) ?? true,
              clipboard.write(.text(hex)) else { return false }
        // Internal writes are ignored by the clipboard poller. Record once
        // as ordinary text, subject to the same privacy choices as the image.
        let excludedApp = Bundle.main.bundleIdentifier.map { bundle in
            prefs.excluded.contains { $0.caseInsensitiveCompare(bundle) == .orderedSame }
        } ?? false
        if prefs.recording && !reference.excluded && !containsExcludedSource && !excludedApp {
            store.recordEditorText(hex, preserving: reference.recordID)
        }
        return true
    }

    func ensureCaptureAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        if inform("允许 KitPetch 截图和录屏", "仅在你主动截图或录制时采集画面，不录制声音。授权后请重试，若系统要求，请退出并重新打开 KitPetch。", button: "前往授权", secondary: "取消") {
            requestScreen()
        }
        return false
    }

    func capture(_ mode: CaptureMode) {
        let source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let excluded = prefs.excluded
        closeHistory(animated: false)
        toastPanel?.orderOut(nil)
        guard ensureCaptureAccess() else { return }
        beginStillCapture()
        captureService.capture(mode, visibility: captureVisibility, windowStyle: prefs.windowCaptureStyle,
                               excluding: excluded, delayKeys: keys) { [weak self] result, target, error in
            guard let self else { return }
            self.finishStillCapture()
            if let error { self.toast(error, warning: true) }
            guard let result else { return }
            let privacy = self.captureService.privacy
            let restriction = privacy.restriction(excluding: excluded.union(self.prefs.excluded))
            self.receive(result, on: target, restriction: restriction, composition: self.captureService.windowComposition,
                         source: privacy.source(preferred: source), isWindow: mode == .window)
        }
    }

    /// A supplemental capture is delivered only to the requesting editor.
    /// It never goes through preview, automatic copy, history or auto-save.
    func captureForEditor(_ mode: CaptureMode, reference: ShotReference,
                          completion: @escaping (NSImage?, ShotRestriction?) -> Void) {
        guard let window = editor, editorReference?.sessionID == reference.sessionID,
              !isCapturing, !isPresenting, window.attachedSheet == nil, presentationDepth == 0,
              mode != .screenText, ensureCaptureAccess() else { completion(nil, nil); return }
        closeHistory(animated: false)
        toastPanel?.orderOut(nil)
        beginStillCapture()
        window.orderOut(nil)
        let excluded = prefs.excluded
        captureService.capture(mode, visibility: captureVisibility, excluding: excluded, delayKeys: keys) { [weak self, weak window] image, _, error in
            guard let self else { return }
            self.finishStillCapture()
            guard let window, window === self.editor, self.editorReference?.sessionID == reference.sessionID else { return }
            var restriction = self.captureService.privacy.restriction(excluding: excluded.union(self.prefs.excluded))
            restriction?.supplement = true
            self.focusEditor(window)
            if let error { self.toast(error, warning: true) }
            guard reference.recordID.map(self.store.accessible) ?? true else { completion(nil, nil); return }
            completion(image, restriction)
        }
    }

    func receive(_ image: NSImage, on target: NSScreen?, restriction: ShotRestriction?, composition: WindowComposition? = nil,
                 source: String? = nil, isWindow: Bool = false,
                 prepared: ScrollExport? = nil) {
        var copyStatus: ShotCopyStatus?
        var saved: PreviewAttachment.SavedImage?
        var reference = ShotReference(id: nil, restriction: restriction)
        var encoded: Data?
        if prefs.autoCopy || prefs.autoSave {
            // A failed worker encode must not be repeated synchronously.
            if let png = (prepared == nil ? image.outputPNG() : prepared?.png) {
                encoded = png
                if prefs.autoCopy {
                    copyStatus = ShotHistory(store: store, preserving: protectedEditorRecord)
                        .copy(png: png, reference: &reference, to: clipboard, preferences: prefs)
                }
                if prefs.autoSave { saved = autoSave(png, prepared: prepared) }
            } else { toast("无法转换成 PNG，请在编辑器中重试。", warning: true) }
        }
        // Reopening an edit or a history item must not add a second frame.
        let reuseStyle = !isWindow && composition == nil
        let contentRect = composition?.contentRect
        if prefs.comparison.enabled && !reference.excluded {
            comparisons.enqueue(image, reference: reference, source: source, png: encoded, contentRect: contentRect)
        }
        let outcome = CaptureOutcome(copyStatus: copyStatus, copyFailed: prefs.autoCopy && copyStatus == nil, saved: saved != nil)
        // An uncopied, unsaved shot must always have a way out.
        if !prefs.showPreview {
            if !outcome.needsOutput { return }
            if editor == nil {
                _ = edit(image, reference: reference, needsOutput: true, composition: composition, reuseStyle: reuseStyle)
                return
            }
        }
        presentShot(image, reference: reference, outcome: outcome, on: target, composition: composition,
                    saved: saved, reuseStyle: reuseStyle)
    }

    // Initial captures and committed edits use the same overlay and handlers.
    // Presenting the result must not repeat automatic copy/save/history writes.
    func presentShot(_ image: NSImage, reference: ShotReference,
                     outcome: CaptureOutcome, on target: NSScreen?,
                     replacing slot: ImagePanels.EditSlot? = nil, composition: WindowComposition? = nil,
                     saved: PreviewAttachment.SavedImage? = nil, restoring: RecentPreviews.Item? = nil,
                     reuseStyle: Bool = false) {
        let record = reference.recordID.flatMap { id in store.records.first { $0.id == id } }
        if reference.recordID != nil && record == nil { return }
        if let record, !store.isCurrentAndAccessible(record) { return }
        let contentRect = composition?.contentRect ?? restoring?.contentRect
        if restoring == nil {
            panels.recent.remember(reference, record: record, saved: saved, contentRect: contentRect)
        }
        // A recorded screenshot already has a full-size copy on disk. Do not
        // retain another full raster per item in a long stack.
        let original = record == nil ? image : nil
        let storedPNG = { [weak self] () -> Data? in
            guard let self, let record, self.store.isCurrentAndAccessible(record),
                  case .image(let png) = self.store.content(record.id) else { return nil }
            return png
        }
        let qr = ImagePanels.QRSource(image: {
            original.flatMap(StillFormat.pixels) ?? storedPNG().flatMap(ComparisonPixels.decode)
        }, copy: { [weak self] value in
            self?.clipboard.write(.text(value)) ?? false
        })
        let drag = { [weak self] () -> PreviewAttachment? in
            guard let png = storedPNG() ?? original?.outputPNG(),
                  let attachment = PreviewAttachment(png: png, saved: saved) else {
                self?.toast("无法准备截图附件，请重试。", warning: true)
                return nil
            }
            return attachment
        }
        panels.previewOnLeft = prefs.previewOnLeft
        panels.preview(image, on: target, outcome: outcome, seconds: prefs.previewSeconds,
                       reference: reference, record: record, replacing: slot, restoring: restoring != nil,
                       qr: qr, drag: drag) { [weak self] action in
            guard let self else { return false }
            if let record, !self.store.isCurrentAndAccessible(record) {
                self.panels.closePreview(matching: reference)
                return false
            }
            let stored = storedPNG()
            guard original != nil || stored != nil else {
                self.toast("无法读取原图，请重试。", warning: true)
                return false
            }
            if action == .edit, let composition {
                return self.edit(composition.original, reference: reference, needsOutput: outcome.needsOutput,
                                 composition: composition)
            }
            // A history-backed card already owns a full-resolution PNG.
            // Only decode it for drawing, never to copy or save it again.
            switch action {
            case .compare:
                guard self.prefs.comparison.enabled, !reference.excluded,
                      let pixels = original.flatMap(StillFormat.pixels) ?? stored.flatMap(ComparisonPixels.decode)
                else { return false }
                self.showComparison(pixels, reference: reference, contentRect: contentRect, png: stored)
                return true
            case .copy, .save:
                guard let png = stored ?? original?.outputPNG() else {
                    self.toast("无法转换成 PNG，请在编辑器中重试。", warning: true)
                    return false
                }
                if action == .save {
                    guard self.save(png, record: reference.recordID, didSave: { file in
                        self.panels.recent.remember(reference, record: record, saved: file, contentRect: contentRect)
                    }) else { return false }
                    self.toast("图片已保存")
                    return true
                }
                var copy = reference
                let result = ShotHistory(store: self.store, preserving: self.protectedEditorRecord)
                    .copy(png: png, reference: &copy, to: self.clipboard, preferences: self.prefs)
                if reference.recordID == nil, let id = copy.recordID, let entry = self.store.record(id) {
                    self.panels.recent.remember(copy, record: entry, saved: saved, contentRect: contentRect)
                }
                return result != nil
            case .edit, .pin:
                guard let image = original ?? stored.flatMap({ NSImage(data: $0) }) else {
                    self.toast("无法读取原图，请重试。", warning: true)
                    return false
                }
                if action == .edit {
                    return self.edit(image, reference: reference, needsOutput: outcome.needsOutput, reuseStyle: reuseStyle)
                }
                self.panels.pin(image, id: reference.pinID)
                return true
            }
        }
    }

    // A click on the nonactivating preview may finish after the editor has
    // been ordered front. Keep the editor in that Space and establish both
    // keyboard and main-window routing for the Window menu.
    func focusEditor(_ window: NSWindow) {
        guard editor === window else { return }
        cancelReopen()
        if NSApp.isHidden { NSApp.unhide(nil) }
        let previousKey = NSApp.keyWindow
        focusRequestedWindow(window)
        window.orderFrontRegardless()
        if let sheet = window.attachedSheet {
            sheet.makeKeyAndOrderFront(nil)
            return
        }
        if window.isKeyWindow && !window.isMainWindow { window.makeMain() }
        // Never reactivate the app or take focus from a later interaction.
        DispatchQueue.main.async { [weak self, weak window, weak previousKey] in
            guard let self, let window, self.editor === window, !self.isCapturing,
                  self.panel == nil, self.presentationDepth == 0, NSApp.isActive,
                  NSApp.modalWindow == nil else { return }
            Self.finishEditorFocus(window, key: NSApp.keyWindow, previousKey: previousKey)
        }
    }

    static func finishEditorFocus(_ window: NSWindow, key: NSWindow?, previousKey: NSWindow?) {
        guard window.isVisible, !window.isMiniaturized, window.isOnActiveSpace,
              window.attachedSheet == nil else { return }
        if let key, key !== window {
            guard key === previousKey, key.styleMask.contains(.nonactivatingPanel),
                  !key.canBecomeMain else { return }
        }
        if !window.isKeyWindow { window.makeKey() }
        if window.isKeyWindow && !window.isMainWindow { window.makeMain() }
    }

    func edit(_ image: NSImage, reference: ShotReference, needsOutput: Bool = false,
              composition: WindowComposition? = nil, reuseStyle: Bool = false) -> Bool {
        if let existing = editor {
            if editorReference?.pinID == reference.pinID { focusEditor(existing); return true }
            if editorDirty && !confirmDiscardEdits() { return false }
            existing.close()
        }
        if let id = reference.recordID, !store.accessible(id) { return false }
        let window = mainWindow(title: "KitPetch — 编辑截图", width: 1060, height: 720,
                                minimum: NSSize(width: 760, height: 440))
        window.integrateContentWithTitlebar()
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .auxiliary]
        let hadPreview = panels.beginEditing(reference) { [weak self, weak window] record in
            guard let self, let window, self.editor === window,
                  self.editorReference?.sessionID == reference.sessionID,
                  !self.isCapturing, self.presentationDepth == 0 else { return }
            if let record, !self.store.isCurrentAndAccessible(record) {
                self.panels.closePreview(matching: reference)
                return
            }
            self.focusEditor(window)
        }
        editorReference = reference
        editorDirtyCheck = nil
        editorDirty = false
        editorNeedsOutput = needsOutput
        let host = NSHostingView(rootView: EditorSession(controller: self, store: store, reference: reference,
                                                         image: composition?.original ?? image,
                                                         hadPreview: hadPreview, background: composition?.background ?? .none,
                                                         reuseStyle: reuseStyle))
        host.sizingOptions = []
        window.contentView = host
        editor = window
        focusEditor(window)
        return true
    }

    private func canCommitImage(_ png: Data, record: UUID?) -> Bool {
        guard record != nil else { return true }
        if png.count > HistoryStore.pngLimit {
            inform("无法更新原图", "编辑结果超过单张历史图片的 64 MiB 上限。请裁剪后再试。")
            return false
        }
        if let limit = HistoryStore.bytes(forMB: prefs.storageLimitMB), png.count > limit {
            let title = StorageInput.limitTitle(prefs.storageLimitMB)
            inform("编辑结果超过存储上限", "请在“设置 › 剪贴板 › 本机存储”中点按右上角的“\(title)”调高容量，或裁剪图片后重试。原记录和编辑内容已保留。")
            return false
        }
        return true
    }

    func submit(_ image: NSImage, _ action: ImageAction, reference: ShotReference, supplement: ShotRestriction? = nil,
                completed: ((NSImage, ShotReference, ShotCopyStatus?) -> Void)? = nil) -> Bool {
        if let id = reference.recordID, !store.accessible(id) { return false }
        guard let png = image.outputPNG() else { toast("图片导出失败。", warning: true); return false }
        // A limited copy does not update history. Let the user choose that
        // path even if committing the full-size edit would exceed its quota.
        // An excluded supplement must not replace an existing history entry.
        let destination = supplement.map { ShotReference(id: nil, restriction: $0) } ?? reference
        var saved: PreviewAttachment.SavedImage?
        if action != .save && !canCommitImage(png, record: destination.recordID) { return false }
        switch action {
        case .copy: guard clipboard.write(.image(png)) else { return false }
        case .save: guard save(png, record: reference.recordID, commitsEdit: supplement == nil,
                               didSave: { saved = $0 }) else { return false }
        case .pin: panels.pin(image, id: destination.pinID)
        }
        panels.closePreview(matching: reference)
        panels.recent.forget(reference)
        let updated = ShotHistory(store: store).commit(destination, png: png, copied: action == .copy,
                                                       recording: prefs.recording)
        panels.updatePins(id: destination.pinID, image: image)
        if let old = destination.recordID, updated == nil {
            store.delete(old)
            let remains = store.records.contains { $0.id == old }
            inform("已输出图片，但历史更新失败", remains ?
                   "本机历史可能仍包含原图。请检查磁盘空间，并手动删除原记录。" :
                   "已移除对应的旧记录。请检查本机存储空间。")
        } else if action == .save {
            toast("图片已保存")
        }
        editorDirty = false
        editor?.close()
        if action != .pin {
            var result = destination
            result.recordID = updated
            let status = action == .copy
                ? ShotCopyStatus(recordID: updated, excluded: result.excluded, preferences: prefs) : nil
            completed?(image, result, status)
            if updated == nil, let saved, panels.previewIDs.contains(result.sessionID) {
                panels.recent.remember(result, record: nil, saved: saved)
            }
        }
        return true
    }

    private var fileName: String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        return prefs.stillFormat.filename("KitPetch " + format.string(from: Date()))
    }

    private func autoSave(_ png: Data, prepared: ScrollExport?) -> PreviewAttachment.SavedImage? {
        do {
            try FileManager.default.createDirectory(at: prefs.directory, withIntermediateDirectories: true)
            let format = prefs.stillFormat
            // Settings may have changed while the scroll worker was encoding.
            let encoded = prepared?.format == format ? prepared?.file : format.encoded(fromPNG: png)
            let fallback = encoded == nil
            let name = fallback ? StillFormat.png.filename(fileName) : fileName
            let url = prefs.directory.appendingPathComponent(name)
            try (encoded ?? png).write(to: url, options: .withoutOverwriting)
            if fallback {
                toast("无法编码为 \(format.title)，已改存为无损 PNG。", warning: true)
            }
            return .init(url, contents: encoded ?? png)
        } catch {
            toast("未能自动保存，请检查截图目录或磁盘空间。", warning: true)
            return nil
        }
    }

    /// True means the caller can consume its preview or commit the editor.
    /// A copy-only export owns its own feedback and leaves both in place.
    func save(_ png: Data, record: UUID?, commitsEdit: Bool = false,
              didSave: ((PreviewAttachment.SavedImage) -> Void)? = nil) -> Bool {
        let source = record.flatMap { id in store.records.first { $0.id == id } }
        let dialog = NSSavePanel()
        dialog.title = "保存图片"
        dialog.canCreateDirectories = true
        dialog.allowsOtherFileTypes = false
        dialog.isExtensionHidden = false
        dialog.nameFieldStringValue = fileName
        let picker = StillFormatPicker(panel: dialog, format: prefs.stillFormat)
        try? FileManager.default.createDirectory(at: prefs.directory, withIntermediateDirectories: true)
        dialog.directoryURL = prefs.directory
        guard runModal({ dialog.runModal() }) == .OK, let url = dialog.url else { return false }
        if record != nil && source.map(store.isCurrentAndAccessible) != true {
            inform("未保存", "这条历史记录已变更、过期或被删除。")
            return false
        }
        guard picker.format.matches(url.pathExtension) else {
            inform("未保存", "文件扩展名与所选格式不符，请重新选择文件名。")
            return false
        }
        do {
            if let maximum = try picker.maximumBytes {
                exportCopy(png, source: source, to: url, options: StillExport(format: picker.format, maximumBytes: maximum))
                return false
            }
        } catch {
            inform("未保存", error.localizedDescription)
            return false
        }
        if commitsEdit && !canCommitImage(png, record: record) { return false }
        guard let data = picker.format.encoded(fromPNG: png) else {
            inform("无法导出 \(picker.format.title)", "系统编码器不支持这张图片，请改用无损 PNG。")
            return false
        }
        do {
            try data.write(to: url, options: .atomic)
            didSave?(.init(url, contents: data))
            return true
        } catch {
            inform("未能保存图片", "请检查所选位置的写入权限和磁盘空间。")
            return false
        }
    }

    private func exportCopy(_ png: Data, source: ClipRecord?, to url: URL, options: StillExport) {
        guard pendingStillExports == 0 else { toast("正在生成图片副本，请稍后再试。"); return }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            inform("未保存副本", StillExportError.wouldOverwrite.localizedDescription)
            return
        }
        pendingStillExports += 1
        toast("正在生成图片副本…")
        Task {
            defer { pendingStillExports -= 1 }
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try options.format.encoded(fromPNG: png, maximumBytes: options.maximumBytes)
                }.value
                if let source, !store.isCurrentAndAccessible(source) {
                    inform("未保存副本", "这条历史记录已变更、过期或被删除。")
                    return
                }
                try await Task.detached(priority: .userInitiated) { try options.writeCopy(data, to: url) }.value
                toast("已保存图片副本 · \(StillExportLimit.label(data.count))", reveal: url)
            } catch {
                inform("未保存副本", error.localizedDescription)
            }
        }
    }
}

private struct EditorSession: View {
    @ObservedObject var controller: AppController
    @ObservedObject var store: HistoryStore
    let reference: ShotReference
    let image: NSImage
    let hadPreview: Bool
    let background: ShotBackground
    let reuseStyle: Bool
    @ViewState private var supplement: ShotRestriction?

    private var isCurrent: Bool {
        controller.editor != nil && controller.editorReference?.sessionID == reference.sessionID
    }

    private var canExport: Bool {
        isCurrent && (reference.recordID.map(store.accessible) ?? true)
    }

    private func submit(_ edited: NSImage, _ action: ImageAction) -> Bool {
        guard canExport else { return false }
        let screen = controller.editor?.screen ?? controller.screen
        let slot = controller.panels.previewSlot(matching: reference)
        return controller.submit(edited, action, reference: reference,
                                 supplement: supplement) { image, result, status in
            // Respect an explicit Option-close of the entire stack during editing.
            guard controller.prefs.showPreview, !hadPreview || slot != nil else { return }
            let outcome = CaptureOutcome(copyStatus: status, saved: action == .save)
            controller.presentShot(image, reference: result, outcome: outcome, on: screen, replacing: slot)
        }
    }

    var body: some View {
        let unavailable = reference.recordID.map { !store.accessible($0) } ?? false
        ZStack {
            ImageEditorView(image: image,
                            output: submit,
                            cancel: { if isCurrent { controller.editor?.performClose(nil) } },
                            copyOnly: { edited in
                                guard canExport, let png = edited.outputPNG() else { return false }
                                // Copying a work in progress does not commit, close or duplicate history.
                                return controller.clipboard.write(.image(png))
                            },
                            canExport: { canExport },
                            onDirty: { dirty in
                                guard isCurrent else { return }
                                controller.editorDirty = dirty
                            }, background: background,
                            backgroundMemory: EditorBackgroundMemory(defaults: controller.defaults), reuseStyle: reuseStyle,
                            recapture: { mode, finish in
                                guard canExport else { return }
                                controller.captureForEditor(mode, reference: reference) { result, restriction in
                                    if result != nil, let restriction { supplement = restriction }
                                    finish(result)
                                }
                            },
                            copyColor: { hex in
                                canExport && controller.copySampledColor(hex, reference: reference,
                                                                         containsExcludedSource: supplement != nil)
                            }, bindDirtyCheck: { check in
                                if isCurrent { controller.editorDirtyCheck = check }
                            })
                .opacity(unavailable ? 0 : 1)
                .accessibilityHidden(unavailable)
                .disabled(unavailable)
                .allowsHitTesting(!unavailable)
            if unavailable {
                KP.background
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                    Text("原图已过期或被删除，无法继续编辑。")
                    Button("关闭编辑器") { if isCurrent { controller.editor?.performClose(nil) } }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}
