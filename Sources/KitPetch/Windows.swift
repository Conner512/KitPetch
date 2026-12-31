import AppKit
import SwiftUI
import ApplicationServices

extension AppController {
    var screen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    func focus(_ window: NSWindow) {
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    // A nonactivating preview can temporarily make NSApp appear active.
    // Only an explicit request for a normal window should complete this
    // handoff. Never activate on palette cancellation or in a delayed retry.
    func focusRequestedWindow(_ window: NSWindow) {
        let fromPanel = NSApp.isActive && NSApp.keyWindow?.styleMask.contains(.nonactivatingPanel) == true
        if !fromPanel && window !== settings {
            focus(window)
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        // Ordering the window can end the panel's temporary activation.
        if !NSApp.isActive && window.isVisible && !window.isMiniaturized {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func mainWindow(title: String, width: CGFloat, height: CGFloat, minimum: NSSize? = nil) -> NSWindow {
        let frame = screen?.visibleFrame ?? .init(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: min(width, frame.width - 12), height: min(height, frame.height - 38))
        let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2 - 10)
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if minimum != nil { style.insert(.resizable) }
        let w = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: style, backing: .buffered, defer: false)
        if let minimum { w.contentMinSize = minimum }
        w.title = title
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.backgroundColor = NSColor(KP.background)
        w.titlebarSeparatorStyle = .line
        return w
    }

    func runModal<T>(_ action: () -> T) -> T {
        presentationDepth += 1
        defer { presentationDepth -= 1 }
        NSApp.activate()
        return action()
    }

    @discardableResult
    func inform(_ title: String, _ body: String, button: String = "好", secondary: String? = nil,
                destructive: Bool = false,
                present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        let action = alert.addButton(withTitle: button)
        action.hasDestructiveAction = destructive
        if let secondary {
            let cancel = alert.addButton(withTitle: secondary)
            cancel.keyEquivalent = "\u{1b}"
            if destructive { action.keyEquivalent = ""; cancel.keyEquivalent = "\r" }
        }
        return runModal { present(alert) } == .alertFirstButtonReturn
    }

    func confirmDiscardEdits(multiple: Bool = false) -> Bool {
        inform(multiple ? "放弃所选预览中未保存的修改？" : "放弃未保存的修改？",
               "选择“取消”可返回并保存。已保存的文件和历史记录不会被删除。",
               button: "放弃修改", secondary: "取消", destructive: true, present: presentEditAlert)
    }

    func confirmDiscard() -> Bool {
        inform("放弃未完成的操作？", "未保存的截图、录制和编辑内容将丢失。已保存的文件和历史记录不受影响。", button: "放弃编辑",
               secondary: "继续编辑", destructive: true)
    }

    // A warning can appear between confirmation and delayed acquisition.
    // Treat it like the other transient controls when filtering our process.
    static func makeToastPanel(_ rect: CGRect, interactive: Bool) -> NSPanel {
        let panel = CaptureOverlayPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = !interactive
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        return panel
    }

    func toast(_ text: String, warning: Bool = false, reveal file: URL? = nil) {
        if let onToast { onToast(text); return }
        hideToast?.cancel()
        toastPanel?.orderOut(nil)
        guard let frame = screen?.visibleFrame else { return }
        let content = FeedbackBar(text: text, warning: warning, reveal: file.map { url in
            { [weak self] in
                self?.toastPanel?.orderOut(nil)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        })
        .frame(maxWidth: min(455, frame.width - 24))
        .fixedSize(horizontal: false, vertical: true)
        let view = NSHostingView(rootView: content)
        let size = view.fittingSize
        let rect = NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 30, width: size.width, height: size.height)
        let panel = Self.makeToastPanel(rect, interactive: file != nil)
        panel.contentView = view
        panel.orderFrontRegardless()
        toastPanel = panel
        let item = DispatchWorkItem { [weak self, weak panel] in
            panel?.orderOut(nil)
            if self?.toastPanel === panel { self?.toastPanel = nil }
        }
        hideToast = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (warning || file != nil ? 5 : 1.8), execute: item)
    }

    func togglePanel(on display: NSScreen? = nil) {
        guard panel == nil else { closeHistory(); return }
        guard let screen = display ?? screen else { return }
        historyTarget = clipboard.rememberTarget(captureFocus: prefs.pasteDestination == .activeApp)
        store.purge()
        let docked = DockGeometry.panelFrame(on: screen, height: HistoryPanelView.idealHeight)
        let rect = HistoryPanelLayout.panelFrame(docked: docked, visible: screen.visibleFrame)
        let w = KeyPanel(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .floating
        w.hidesOnDeactivate = false
        w.hasShadow = true
        w.delegate = self
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .auxiliary]
        panel = w
        historyDismissal?.watchClicks()
        refreshPanel()
        historyDismissal?.beginFocus()
        historyMotion.present(w, on: screen) {
            self.focus(w)
            if NSApp.mainWindow == nil { w.makeMain() }
        }
    }

    func refreshPanel() {
        guard let panel else { return }
        let view = HistoryPanelView(store: store, targetName: historyTarget, paused: prefs.paused,
                                    enabled: prefs.history, pauseTitle: prefs.historyPause.menuTitle,
                                    destination: prefs.pasteDestination,
                                    pasteSelectedText: pasteSelectedText,
                                    plainTextKey: keys.failures.contains(.plainText) ? nil : keys.label(.plainText),
                                    recognizedText: imageText.results,
                                    canPasteConfirmedText: clipboard.canPasteConfirmedText,
                                    useRecognizedText: { [weak self] in self?.useRecognizedText($0, paste: $1) },
                                    requestRecognition: { [weak self] item in
                                        guard let self else { return }
                                        self.imageText.request(item, in: self.store)
                                    },
                                    mergeText: { [weak self, weak panel] records in
                                        guard let self, let panel, self.panel === panel else { return false }
                                        return self.mergeHistoryText(records)
                                    }, playback: historyPlayback) { [weak self] action, id in
            self?.perform(action, id: id)
        }
        if let host = historyMotion.host(in: panel) as? NSHostingView<HistoryPanelView> {
            host.rootView = view
        } else {
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            panel.contentView = host
        }
    }

    func closeHistory(animated: Bool = true) {
        quickLook?.close()
        let old = panel
        panel = nil
        historyTarget = nil
        historyMotion.dismiss(old, animated: animated)
    }

    func validateOpenRecords() {
        panels.removeInvalidPreviews { store.isCurrentAndAccessible($0) }
        // A redacted copy can replace the image without changing its UUID.
        // Validate the exact version the user opened, including the sequence.
        if let item = historyPlayback.current, !store.isCurrentAndAccessible(item) ||
            (store.ownsRecording(item.id) && store.managedRecordingURL(for: item) == nil) {
            historyPlayback.stop()
        }
        if let quickItem, !store.isCurrentAndAccessible(quickItem) { quickLook?.close() }
        if let editorRecord, !store.records.contains(where: { $0.id == editorRecord }) {
            editor?.close()
            toast("图片已删除或到期，编辑器已关闭。", warning: true)
        }
    }

    func pasteAsPlainText() {
        // A focused editor or search field owns its own text input.
        if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isEditable, NSApp.isActive {
            editor.pasteAsPlainText(nil)
        } else if quickLook?.isKeyWindow == true, let item = quickItem {
            guard store.isCurrentAndAccessible(item) else { return }
            perform(.plainText, id: item.id)
        } else if panel?.isKeyWindow == true {
            pasteSelectedText.send()
        } else if panel != nil || NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            toast("请先在目标应用中选中输入位置。")
        } else {
            clipboard.pastePlainText { [weak self] in self?.manualPaste() }
        }
    }

    @discardableResult
    func mergeHistoryText(_ records: [ClipRecord]) -> Bool {
        let invalid = "所选文本已变更或不可用，请重新选择。"
        guard let draft = HistoryTextSelection(validating: records), let text = draft.text(in: store) else {
            toast(invalid, warning: true)
            return false
        }
        return sendHistoryText(text, copied: "已合并复制，请按 ⌘V 粘贴", invalid: invalid) { draft.isValid(in: $0) }
    }

    private func pasteSingleLine(_ item: ClipRecord) {
        guard item.isText, store.isCurrentAndAccessible(item), case let .text(raw)? = store.content(item.id) else { return }
        // CRLF forms one Swift Character. Filter scalars to preserve all
        // other whitespace, Unicode separators and literal escape sequences.
        let line = String(raw.unicodeScalars.filter { $0 != "\r" && $0 != "\n" })
        guard !line.isEmpty else {
            toast("去换行后没有可粘贴的文字。", warning: true)
            return
        }
        _ = sendHistoryText(line, copied: "已去换行复制，请按 ⌘V 粘贴", invalid: "文本已变更或不可用，请重新选择。") {
            $0.isCurrentAndAccessible(item)
        }
    }

    private func sendHistoryText(_ text: String, copied: String, invalid: String,
                                 isValid: @escaping (HistoryStore) -> Bool) -> Bool {
        guard prefs.pasteDestination == .activeApp, historyTarget != nil, clipboard.canPasteConfirmedText else {
            guard clipboard.write(.text(text)) else { return false }
            closeHistory()
            toast(copied)
            return true
        }
        closeHistory()
        clipboard.pasteConfirmedText(text, valid: { [weak self] in
            guard let self else { return false }
            return self.prefs.pasteDestination == .activeApp && isValid(self.store)
        }) { [weak self] in
            guard let self else { return }
            self.toast(isValid(self.store) ? "未能安全粘贴，请返回原输入框重新选择。" : invalid,
                       warning: true)
        }
        return true
    }

    func perform(_ action: HistoryAction, id: UUID?) {
        switch action {
        case .settings: showSettings(.clipboard); return
        case .pause(let command): applyHistoryPause(command); return
        case .resume:
            if prefs.history { setHistoryPause(.recording) } else { enableHistory() }
            return
        case .close: closeHistory(); return
        case .pasteSingleLine:
            if let id, let item = store.record(id) { pasteSingleLine(item) }
            return
        case .delete:
            guard let id, let item = store.record(id) else { return }
            if id == editorRecord && editorDirty && !confirmDiscard() { return }
            if item.isFile && store.ownsRecording(id) {
                guard inform("删除这条历史记录？", "尚未另存的录制副本会一并删除，无法恢复。已另存的文件不受影响。",
                             button: "删除", secondary: "取消", destructive: true) else { return }
            }
            // A modal confirmation can outlive the exact revision being deleted.
            guard store.isCurrentAndAccessible(item) else { return }
            store.delete(id)
            return
        default: break
        }
        if action == .plainText, id == nil { toast("请先选择一条文本记录。"); return }
        guard let id, store.accessible(id) else { return }
        if action == .plainText, store.record(id)?.isText != true {
            toast("请选择文本记录进行纯文本粘贴。")
            return
        }
        guard let content = store.content(id) else { return }
        // File selections never post a paste event into a text field or a
        // Finder window whose destination directory we cannot establish.
        if case .files(let urls) = content {
            switch action {
            case .copy, .paste:
                if clipboard.write(content) {
                    closeHistory()
                    toast("已复制 \(urls.count) 项，请按 ⌘V 粘贴")
                }
            case .reveal:
                let parents = Set(urls.map { $0.deletingLastPathComponent().path })
                if parents.count > 1 { showQuickLook(content, id: id) }
                else { revealFiles(urls) }
            case .preview: showQuickLook(content, id: id)
            default: break
            }
            return
        }
        switch action {
        case .paste, .plainText:
            if prefs.pasteDestination == .clipboard {
                if clipboard.write(content) { closeHistory(); toast("已复制到剪贴板") }
                return
            }
            let hasTarget = historyTarget != nil
            closeHistory()
            if !hasTarget {
                if clipboard.write(content) { toast("已复制，请按 ⌘V 粘贴") }
                return
            }
            clipboard.paste(content) { [weak self] in self?.manualPaste() }
        case .copy:
            if clipboard.write(content) { closeHistory(); toast("已复制") }
        case .preview:
            showQuickLook(content, id: id)
        case .edit, .pin, .save:
            guard case .image(let png) = content, let image = NSImage(data: png) else { return }
            if action == .save {
                if save(png, record: id) { toast("图片已保存") }
            } else if action == .pin {
                panels.pin(image, id: id)
                closeHistory()
            } else {
                closeHistory()
                _ = edit(image, reference: ShotReference(id: id))
            }
        default: break
        }
    }

    private func revealFiles(_ urls: [URL]) {
        guard FileReferences.available(urls) else {
            toast("原文件已移动、删除或暂时无法访问。", warning: true)
            return
        }
        closeHistory()
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private func manualPaste() {
        guard !prefs.pasteExplained, !(AXIsProcessTrusted() && CGPreflightPostEventAccess()) else {
            toast("已复制，请按 ⌘V 粘贴", warning: true)
            return
        }
        prefs.pasteExplained = true
        if inform("已复制，请手动粘贴", "KitPetch 需要“\(PermissionLabels.directPaste)”权限才能确认原输入框并发送一次 ⌘V。你可以稍后在设置中授权。", button: "打开系统设置", secondary: "以后再说") {
            requestAccessibility()
        }
    }

    func showQuickLook(_ content: ClipContent, id: UUID) {
        // Managed recordings belong to the inspector, never to a child panel.
        guard let panel, store.accessible(id), !store.ownsRecording(id),
              let item = store.record(id) else { return }
        quickLook?.close()
        historyMotion.settle(panel)
        let frame = panel.screen?.visibleFrame ?? panel.frame
        let width = min(frame.width - 48, 780)
        let height = min(frame.height - 70, max(265, min(550, frame.height - panel.frame.height - 92)))
        let rect = NSRect(x: frame.midX-width/2, y: min(frame.maxY - height - 40, panel.frame.maxY + 14),
                          width: width, height: height)
        let w = KeyPanel(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        if case .files = content {
            w.title = item.isVideo ? "视频位置" : "文件位置"
        } else {
            w.title = "内容预览"
        }
        w.delegate = self
        w.level = panel.level
        w.contentMinSize = .init(width: 300, height: 200)
        let host = NSHostingView(rootView: HistoryPreview(content: content,
                                                         videos: item.isVideo,
                                                         reveal: { [weak self] index in
            guard let self, self.store.isCurrentAndAccessible(item),
                  case .files(let list) = self.store.content(id), list.indices.contains(index) else { return }
            self.revealFiles([list[index]])
        }) { [weak self, weak w] in
            w?.close()
            self?.panel?.makeKeyAndOrderFront(nil)
        })
        host.sizingOptions = []
        w.contentView = host
        quickLook = w
        quickItem = item
        panel.addChildWindow(w, ordered: .above)
        w.makeKeyAndOrderFront(nil)
    }
}

struct FeedbackBar: View {
    let text: String
    let warning: Bool
    let reveal: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: warning ? "exclamationmark.triangle" : "checkmark.circle")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(warning ? KP.color(0xA45100, 0xFFD289) : KP.color(0x087C70, 0x8AE6C6))
                .accessibilityHidden(true)
            Text(text).font(.system(size: 14, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            if let reveal {
                Button("在访达中显示", action: reveal)
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .controlSize(.regular).fixedSize()
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .frame(minHeight: 52)
        .background(KPGlass(radius: 26))
        .accessibilityElement(children: .contain)
    }
}

private struct HistoryPreview: View {
    let content: ClipContent
    let videos: Bool
    let reveal: (Int) -> Void
    let dismiss: () -> Void
    var body: some View {
        Group {
            switch content {
            case .files(let urls):
                FileSelectionPreview(urls: urls, videos: videos, reveal: reveal)
            case .text(let text):
                ScrollView {
                    Text(verbatim: text).font(.system(size: 16)).lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(22)
                }
            case .image(let png):
                if let image = NSImage(data: png), let pixels = StillFormat.pixels(of: image) {
                    HistoryPixelPreview(pixels: pixels)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KP.background)
        .focusable().focusEffectDisabled()
        .onKeyPress(.space) { dismiss(); return .handled }
        .onExitCommand(perform: dismiss)
    }
}

/// Present the original image directly. Very tall captures open at reading
/// width, with the first screen visible. Clicking toggles pixel inspection.
struct HistoryPixelPreview: View {
    let pixels: CGImage
    @Environment(\.displayScale) private var density
    @ViewState private var actual = false

    static func size(pixels: CGSize, available: CGSize, density: CGFloat, actual: Bool) -> CGSize {
        let scale = max(1, density)
        let w = max(1, pixels.width), h = max(1, pixels.height)
        let fitWidth = max(1, available.width - 20) * scale / w
        let fitHeight = max(1, available.height - 20) * scale / h
        let ratio = actual ? 1 : min(1, h > w * 2 ? fitWidth : min(fitWidth, fitHeight))
        return CGSize(width: max(1, (w * ratio).rounded()) / scale,
                      height: max(1, (h * ratio).rounded()) / scale)
    }

    var body: some View {
        GeometryReader { area in
            let requested = Self.size(pixels: CGSize(width: pixels.width, height: pixels.height),
                                      available: area.size, density: density, actual: actual)
            ScrollView([.horizontal, .vertical]) {
                Image(decorative: pixels, scale: density)
                    .resizable().interpolation(actual ? .none : .high)
                    .frame(width: requested.width, height: requested.height)
                    .padding(10)
                    .frame(minWidth: area.size.width, minHeight: area.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture { actual.toggle() }
                    .help(actual ? "点按以适合窗口" : "点按查看实际像素")
                    .accessibilityLabel("图片预览").accessibilityAddTraits(.isButton)
                    .accessibilityAction { actual.toggle() }
            }
            .defaultScrollAnchor(.topLeading)
            .overlay(alignment: .bottomTrailing) {
                Button(actual ? "适合窗口" : "100%") { actual.toggle() }
                    .font(.system(size: 12, weight: .medium)).buttonStyle(.plain)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(KPGlass(radius: 16))
                    .padding(14).focusable(false)
                    .accessibilityLabel(actual ? "适合窗口" : "实际像素")
            }
        }
    }
}

struct FileSelectionPreview: View {
    let urls: [URL]
    var videos = false
    let reveal: (Int) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(videos ? "\(urls.count) 个视频" : "\(urls.count) 个项目").font(.headline)
                Spacer()
                Text("删除历史记录会保留原文件").font(.callout).foregroundStyle(.secondary)
            }.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(urls.indices, id: \.self) { index in
                        let url = urls[index]
                        HStack(spacing: 12) {
                            if videos {
                                HistoryVideoFormatBadge(url: url, compact: true)
                            } else {
                                HistoryFileIcon(url: url, size: 36)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: FileReferences.name(url)).font(.body.weight(.medium))
                                Text(verbatim: FileReferences.location(url)).font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            .lineLimit(1).truncationMode(.middle)
                            .help(url.path)
                            Spacer(minLength: 4)
                            Button { reveal(index) } label: {
                                Image(systemName: "magnifyingglass")
                                    .frame(width: 24, height: 21)
                            }
                            .help("在访达中显示")
                            .accessibilityLabel("在访达中显示" + FileReferences.name(url))
                        }.padding(.horizontal, 20).padding(.vertical, 11)
                        if index != urls.count - 1 { Divider().padding(.leading, 68) }
                    }
                }
            }
        }
        .background(KP.background)
    }
}
