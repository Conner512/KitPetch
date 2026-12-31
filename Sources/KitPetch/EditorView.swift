import SwiftUI
import UniformTypeIdentifiers

private typealias EditorState<Value> = State<Value>

/// The sidebar and contextual controls occupy their own space. Selecting a
/// mark during mouseDown must not move the image underneath the pointer.
struct ImageEditorLayout {
    static let groups: [[EditorTool]] = [
        [.select, .crop],
        [.rect, .filledRect, .ellipse, .line, .arrow],
        [.text, .number, .highlighter, .highlight, .pen, .mask, .magnifier]
    ]

    let compact: Bool
    let viewport: CGSize
    let styleHeight: CGFloat
    let railWidth: CGFloat
    let footerHeight: CGFloat
    let buttonSize: CGFloat

    init(size: CGSize) {
        compact = EditorMetrics.isCompact(size)
        railWidth = compact ? 92 : 60
        footerHeight = compact ? 42 : 54
        styleHeight = compact ? 50 : 62
        let headerHeight = EditorMetrics.headerHeight(compact: compact)
        // Reserve spacing for dividers and insets even at minimum height.
        let railRoom = size.height - headerHeight - footerHeight - 24 - 22 - 12
        let rows = Self.groups.reduce(0) { [compact] count, group in
            let controls = group.count + (group.contains(.arrow) ? 1 : 0)
            return count + (compact ? (controls + 1) / 2 : controls)
        }
        buttonSize = min(compact ? 36 : 40, floor(railRoom / CGFloat(rows)))
        viewport = CGSize(width: max(1, size.width - 20 - railWidth - 20),
                          height: max(1, size.height - headerHeight - footerHeight - styleHeight))
    }

    enum Control: Hashable {
        case tool(EditorTool), pickColor
    }

    func rows(_ tools: [EditorTool]) -> [[Control]] {
        var controls = tools.map(Control.tool)
        if tools.contains(.arrow) { controls.append(.pickColor) }
        let columns = compact ? 2 : 1
        return stride(from: 0, to: controls.count, by: columns).map {
            Array(controls[$0...].prefix(columns))
        }
    }
}

@MainActor
struct ImageEditorView: View {
    let output: (NSImage, ImageAction) -> Bool
    let cancel: () -> Void
    let copyOnly: ((NSImage) -> Bool)?
    let canExport: () -> Bool
    let onDirty: (Bool) -> Void
    private let bindDirtyCheck: (@escaping () -> Bool) -> Void
    typealias Recapture = (CaptureMode, @escaping (NSImage?) -> Void) -> Void
    let recapture: Recapture?
    let copyColor: ((String) -> Bool)?
    @EditorState private var colorPicking = false
    @EditorState private var colorMessage: String?

    @EditorState private var document: EditorDocument
    @EditorState private var brush = EditorBrush()
    @EditorState private var selected: UUID?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    private var t: BackgroundText { BackgroundText(locale) }
    @EditorState private var zoom: CGFloat?
    @EditorState private var editing: EditorMark?
    @EditorState private var renderFailed = false
    @EditorState private var showBackground = false
    @EditorState private var backgroundOrigin: EditorDocument?
    private let backgroundMemory: EditorBackgroundMemory?
    @EditorState private var rememberBackground: Bool
    @EditorState private var selectingFiles = false
    @EditorState private var loading = false
    @EditorState private var importIssue: String?
    @EditorState private var placement: PhotoPlacement = .overlay
    @EditorState private var dragSession: UUID?

    init(image: NSImage, output: @escaping (NSImage, ImageAction) -> Bool,
         cancel: @escaping () -> Void,
         copyOnly: ((NSImage) -> Bool)? = nil, canExport: @escaping () -> Bool = { true },
         onDirty: @escaping (Bool) -> Void = { _ in }, background: ShotBackground = .none,
         backgroundMemory: EditorBackgroundMemory? = nil, reuseStyle: Bool = false,
         recapture: Recapture? = nil, backgroundPanelOpen: Bool = false,
         copyColor: ((String) -> Bool)? = nil,
         bindDirtyCheck: @escaping (@escaping () -> Bool) -> Void = { _ in }) {
        self.output = output
        self.cancel = cancel
        self.copyOnly = copyOnly
        self.canExport = canExport
        self.onDirty = onDirty
        self.bindDirtyCheck = bindDirtyCheck
        self.recapture = recapture
        self.copyColor = copyColor
        self.backgroundMemory = backgroundMemory
        let remembered = backgroundMemory?.remembered
        _rememberBackground = State(initialValue: remembered != nil)
        _document = State(initialValue: EditorDocument(image: image, background: background,
                                                        remembered: reuseStyle ? remembered : nil))
        _showBackground = State(initialValue: backgroundPanelOpen)
        if backgroundPanelOpen { _brush = State(initialValue: EditorBrush(tool: .select)) }
    }

    private var activeMark: EditorMark? { editing ?? document.state.marks.first { $0.id == selected } }
    private static func hasChanges(_ document: EditorDocument, draft: EditorMark?) -> Bool {
        if document.isModified { return true }
        guard let draft, case .text(let value) = draft.kind else { return false }
        // finishText ignores an empty or whitespace-only draft.
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private let zoomSteps: [CGFloat] = [0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8]

    var body: some View {
        GeometryReader { frame in
            let layout = ImageEditorLayout(size: frame.size)
            // Borrow the unused inspector space. The canvas keeps the same
            // origin and scale when a mouse-down reveals mark controls.
            let compactFilm = layout.compact || layout.viewport.width < 760
            let panelHeight = EditorBackgroundPanel.height(compact: compactFilm)
            let inset: CGFloat = compactFilm ? 8 : 12
            let filmHeight = panelHeight + inset
            let area = CGSize(width: layout.viewport.width, height: layout.viewport.height +
                              (showBackground ? layout.styleHeight - filmHeight : 0))
            let fitMargin: CGFloat = showBackground && compactFilm ? 18 : 50
            let crop = document.layout.size
            // Fit and manual zoom use image pixels, even across displays.
            let fit = max(0.001, min(1, (area.width - fitMargin) * displayScale / crop.width,
                                      (area.height - fitMargin) * displayScale / crop.height))
            VStack(spacing: 0) {
                header(compact: layout.compact)
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        canvas(area: area, fit: fit)
                        if showBackground {
                            EditorBackgroundPanel(background: backgroundBinding, document: document,
                                                  compact: compactFilm, close: { setPanel(false) },
                                                  onInteraction: backgroundInteraction, remember: rememberBinding,
                                                  inspector: hasInspector ? AnyView(contextBar(compact: compactFilm)) : nil,
                                                  returnToFilm: { setPanel(true) })
                                .padding(.horizontal, inset).padding(.bottom, inset)
                                .frame(width: area.width, height: filmHeight)
                        } else {
                            contextBar(compact: layout.compact)
                                .frame(width: area.width, height: layout.styleHeight, alignment: .top)
                        }
                    }
                    tools(layout)
                        .disabled(document.original == nil)
                        .padding(.trailing, 20)
                }
                .background(KP.color(0xE2E8F0, 0x13171F), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.horizontal, 10)
                footer(zoom ?? fit).frame(height: layout.footerHeight)
            }
        }
        .frame(minWidth: 760, minHeight: 440)
        .tint(KP.accent)
        .background(KP.background)
        .onAppear {
            dragSession = UUID()
            // A close event can arrive before SwiftUI dispatches onChange.
            // Read both live bindings without retaining the session's callbacks.
            let shot = $document, draft = $editing
            bindDirtyCheck { Self.hasChanges(shot.wrappedValue, draft: draft.wrappedValue) }
        }
        .onDisappear { dragSession = nil }
        .onChange(of: document.state.crop) { _, _ in zoom = nil }
        .onChange(of: Self.hasChanges(document, draft: editing)) { _, dirty in onDirty(dirty) }
        // Observe completed gestures (including undo and redo), not every tick
        // of a slider or an automatic refresh of a window's wallpaper.
        .onChange(of: backgroundOrigin?.state.background ?? document.state.background) { old, new in
            guard rememberBackground else { return }
            if old.style == .wallpaper, new.style == .wallpaper, old.imagePixels !== new.imagePixels { return }
            backgroundMemory?.save(new)
        }
        .onExitCommand {
            if colorPicking { colorPicking = false; colorMessage = nil }
            else if editing != nil { finishText(false) }
            else if showBackground { setPanel(false) }
            else { cancel() }
        }
        .fileImporter(isPresented: $selectingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): if !urls.isEmpty { load(.files(urls)) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { importIssue = error.localizedDescription }
            }
        }
        .alert(t("无法添加图片"), isPresented: Binding(get: { importIssue != nil }, set: { if !$0 { importIssue = nil } })) {
            Button(t("好"), role: .cancel) {}
        } message: {
            Text(importIssue ?? "")
        }
        .alert(t("无法生成图片"), isPresented: $renderFailed) {
            Button(t("好"), role: .cancel) {}
        } message: {
            Text(t("编辑内容已保留。请尝试缩小留白、更改画布比例或裁剪后再次输出。"))
        }
    }

    private var hasInspector: Bool { colorPicking || activeMark?.photo != nil || optionTool != nil }

    @ViewBuilder private func contextBar(compact: Bool) -> some View {
        ZStack {
            if colorPicking { colorHint(compact: compact) }
            else if let photo = activeMark, photo.photo != nil { photoBar(photo, compact: compact) }
            else if let tool = optionTool { styleBar(tool, compact: compact) }
        }
    }

    @ViewBuilder private func canvas(area: CGSize, fit: CGFloat) -> some View {
        Group {
            if document.original == nil {
                ContentUnavailableView {
                    Label(t("无法打开图片"), systemImage: "photo.badge.exclamationmark")
                } description: {
                    Text(t("未能读取图像像素，请重新截图。"))
                }
            } else {
                EditorCanvas(document: $document, selected: $selected, brush: drawingBrush,
                             zoom: $zoom, fit: fit, displayScale: displayScale, backgroundPanelOpen: showBackground,
                             textDraft: $editing, finishText: finishText, colorPicking: $colorPicking,
                             didPickColor: pickedColor, editText: beginText)
                    .dropDestination(for: URL.self) { urls, _ in
                        guard !loading, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                        load(.files(urls))
                        return true
                    }
                    .overlay(alignment: .top) {
                        if let colorMessage {
                            Text(colorMessage)
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.1), radius: 4)
                                .padding(.top, 8).allowsHitTesting(false)
                                .task(id: colorMessage) {
                                    do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
                                    self.colorMessage = nil
                                }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !document.layout.isValid {
                            Text(t("画布过大，请减少留白或调整比例"))
                                .font(.callout).padding(8).background(.regularMaterial, in: Capsule())
                        }
                    }
            }
        }
        .frame(width: area.width, height: area.height)
    }

    private func header(compact: Bool) -> some View {
        KPEditorHeader(size: document.layout.size, compact: compact, canExport: document.original != nil && !loading,
                       save: { submit(.save) }, done: { submit(.copy) }, image: true, editingText: editing != nil) {
            HStack(spacing: 0) {
                Button { undo() } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 36, height: 32)
                }
                .help(t("撤销") + "  ⌘Z").accessibilityLabel(t("撤销"))
                .keyboardShortcut(editing == nil ? KeyboardShortcut("z", modifiers: .command) : nil)
                .disabled(!document.canUndo && editing == nil)
                Button { selected = nil; document.redo() } label: {
                    Image(systemName: "arrow.uturn.forward").frame(width: 36, height: 32)
                }
                .help(t("重做") + "  ⇧⌘Z").accessibilityLabel(t("重做"))
                .keyboardShortcut(editing == nil ? KeyboardShortcut("z", modifiers: [.command, .shift]) : nil)
                .disabled(!document.canRedo || editing != nil)
                Divider().frame(height: 18).padding(.horizontal, 5)
                addMenu
                Button { setPanel(!showBackground) } label: {
                    Image(systemName: "photo.on.rectangle").frame(width: 36, height: 32)
                }
                .buttonStyle(EditorIconStyle(chosen: showBackground))
                .accessibilityIdentifier("editor.background.open")
                .accessibilityLabel(t("背景")).help(t("背景 · 渐变、纯色、壁纸和自选图片"))
                .accessibilityAddTraits(showBackground ? .isSelected : [])
            }
            .buttonStyle(EditorIconStyle())
            .font(.system(size: 15, weight: .medium))
            .padding(2)
            .background(Color.primary.opacity(0.055), in: Capsule())
            .disabled(document.original == nil || loading)
        } secondary: {
            Button(t("仅复制")) {
                if let copyOnly, let result = render() { _ = copyOnly(result) }
            }
            .disabled(copyOnly == nil || document.original == nil || loading)
            .keyboardShortcut(editing == nil ? KeyboardShortcut("c", modifiers: .command) : nil)
            .help(t("仅复制图片") + "  ⌘C").accessibilityLabel(t("仅复制图片"))
        }
    }

    private var addMenu: some View {
        Menu {
            Section(t("添加截图")) {
                Button(t("截取区域…"), systemImage: "rectangle.dashed") { capture(.area) }
                Button(t("截取窗口…"), systemImage: "macwindow") { capture(.window) }
                Button(t("截取屏幕…"), systemImage: "display") { capture(.screen) }
            }.disabled(recapture == nil)
            Divider()
            Button(t("从文件添加…"), systemImage: "folder") {
                finishText(true)
                selectingFiles = true
            }.keyboardShortcut("o", modifiers: .command)
            Button(t("粘贴图片"), systemImage: "doc.on.clipboard") {
                do { load(try ClipboardService.editorInput()) }
                catch { importIssue = error.localizedDescription }
            }.keyboardShortcut(editing == nil ? KeyboardShortcut("v", modifiers: .command) : nil)
            Divider()
            Picker(t("添加方式"), selection: $placement) {
                ForEach(PhotoPlacement.allCases, id: \.self) { mode in
                    Label(t(mode.rawValue), systemImage: mode.symbol).tag(mode)
                }
            }.pickerStyle(.inline)
        } label: {
            Group {
                if loading { ProgressView().controlSize(.small) }
                else { Image(systemName: "photo.badge.plus") }
            }
            .frame(width: 36, height: 32).contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(EditorIconStyle()).fixedSize()
        .accessibilityLabel(t("添加图片")).help(t("添加图片 · 补截、从文件添加或粘贴"))
    }

    private func capture(_ mode: CaptureMode) {
        guard let recapture, !loading, canExport() else { return }
        finishText(true)
        recapture(mode) { image in
            guard let image, canExport() else { return }
            guard let pixels = StillFormat.pixels(of: image) else {
                importIssue = EditorPhoto.ReadError.invalid.localizedDescription
                return
            }
            insert([EditorPhoto(pixels: pixels)])
        }
    }

    private func load(_ input: EditorImageInput) {
        guard !loading, canExport() else { return }
        finishText(true)
        loading = true
        Task { @MainActor in
            defer { loading = false }
            do {
                let photos = try await Task.detached(priority: .userInitiated) { try input.decode() }.value
                if canExport(), dragSession != nil { insert(photos) }
            } catch { importIssue = error.localizedDescription }
        }
    }

    private func insert(_ photos: [EditorPhoto]) {
        colorPicking = false
        finishText(true)
        do {
            selected = try document.insert(photos, placement: placement)
            if brush.tool == .crop { brush.tool = .select }
            zoom = nil
        } catch { importIssue = error.localizedDescription }
    }

    private func setPanel(_ open: Bool) {
        colorPicking = false
        finishText(true)
        backgroundOrigin = nil
        if open { selected = nil; brush.tool = .select }
        showBackground = open
        zoom = nil
    }

    private var rememberBinding: Binding<Bool>? {
        guard let backgroundMemory else { return nil }
        return Binding(get: { rememberBackground }, set: { enabled in
            rememberBackground = enabled
            backgroundMemory.save(enabled ? document.state.background : nil)
        })
    }

    private func backgroundInteraction(_ active: Bool) {
        backgroundOrigin = active ? document : nil
    }

    private var backgroundBinding: Binding<ShotBackground> {
        Binding(get: { document.state.background }, set: { new in
            finishText(true)
            var working = document
            if let base = backgroundOrigin, base.state.marks == document.state.marks,
               base.state.crop == document.state.crop, base.state.originalClip == document.state.originalClip {
                working = base
            }
            working.setBackground(new)
            document = working
            zoom = nil
        })
    }

    private func beginText(_ mark: EditorMark) {
        selected = nil
        editing = mark
    }

    private func finishText(_ commit: Bool) {
        guard var mark = editing else { return }
        editing = nil
        if commit, let value = mark.label?.string, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mark.fitLabel(in: document.state.crop)
            document.put(mark)
            selected = mark.id
        } else {
            selected = document.state.marks.first(where: { $0.id == mark.id })?.id
        }
    }

    private func undo() {
        if editing != nil { finishText(false); return }
        backgroundOrigin = nil
        selected = nil
        document.undo()
    }

    private func photoBar(_ mark: EditorMark, compact: Bool) -> some View {
        HStack(spacing: compact ? 10 : 14) {
            Text(t("图片"))
            Text("\(Int(mark.bounds.width.rounded())) × \(Int(mark.bounds.height.rounded())) px")
                .monospacedDigit().foregroundStyle(KP.muted)
            Divider().frame(height: 20)
            Button(t("置顶"), systemImage: "square.2.layers.3d.top.filled") { document.reorderPhoto(mark.id, front: true) }
                .disabled(document.state.photos.last?.id == mark.id)
            Button(t("置底"), systemImage: "square.2.layers.3d.bottom.filled") { document.reorderPhoto(mark.id, front: false) }
                .disabled(document.state.photos.first?.id == mark.id)
            Divider().frame(height: 20)
            EditorDeleteMark { document.delete(id: mark.id); selected = nil }
        }
        .buttonStyle(.plain)
        .editorBar(compact: compact)
    }

    private func tools(_ layout: ImageEditorLayout) -> some View {
        VStack(spacing: 0) {
            ForEach(ImageEditorLayout.groups.indices, id: \.self) { index in
                if index > 0 {
                    KPDivider().padding(.horizontal, 12).padding(.vertical, 5)
                }
                let rows = layout.rows(ImageEditorLayout.groups[index])
                ForEach(rows.indices, id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(rows[row], id: \.self) { tool in
                            switch tool {
                            case .tool(let editor): toolButton(editor, size: layout.buttonSize)
                            case .pickColor: colorButton(size: layout.buttonSize)
                            }
                        }
                    }
                }
            }
        }
        .frame(width: layout.railWidth)
        .padding(.vertical, 12)
        .background {
            KPGlass(radius: layout.compact ? 23 : 30)
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
    }

    private func toolButton(_ tool: EditorTool, size: CGFloat) -> some View {
        let chosen = !colorPicking && brush.tool == tool
        return Button {
            colorPicking = false
            colorMessage = nil
            finishText(true)
            selected = nil
            brush.tool = tool
        } label: {
            Image(systemName: tool.symbol)
                .font(.system(size: size * 0.45, weight: chosen ? .semibold : .medium))
                .frame(width: size - 4, height: size - 4)
        }
        .buttonStyle(EditorIconStyle(chosen: chosen))
        .frame(width: size, height: size)
        .accessibilityLabel(toolName(tool))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help(toolHint(tool))
    }

    private func colorButton(size: CGFloat) -> some View {
        Button {
            colorMessage = nil
            colorPicking.toggle()
        } label: {
            Image(systemName: "eyedropper")
                .font(.system(size: size * 0.45, weight: colorPicking ? .semibold : .medium))
                .frame(width: size - 4, height: size - 4)
        }
        .buttonStyle(EditorIconStyle(chosen: colorPicking))
        .frame(width: size, height: size)
        .accessibilityLabel(t("取色"))
        .accessibilityAddTraits(colorPicking ? .isSelected : [])
        .disabled(editing != nil || loading || copyColor == nil)
        .help(editing != nil ? t("请先结束文字编辑再取色") : t("取色 · 单击图片复制像素的 sRGB 色值"))
    }

    private func colorHint(compact: Bool) -> some View {
        HStack(spacing: 12) {
            Label(t("点按像素复制色值"), systemImage: "eyedropper")
            Text("sRGB  #RRGGBB").font(.system(size: 12, design: .monospaced)).foregroundStyle(KP.muted)
            Divider().frame(height: 18)
            Button(t("取消") + "  Esc") { colorPicking = false; colorMessage = nil }.buttonStyle(.plain)
        }
        .editorBar(compact: compact)
    }

    private func pickedColor(_ hex: String?) {
        guard let hex else { colorMessage = t("像素完全透明，未复制"); return }
        if canExport(), copyColor?(hex) == true {
            colorMessage = t("已复制") + " " + hex
        } else {
            colorMessage = t("未能复制色值，请重试")
        }
    }

    private func toolName(_ tool: EditorTool) -> String {
        switch tool {
        case .mask: RecordingStrings.text("mask.name", table: "Editor", language: locale.identifier)
        case .magnifier: RecordingStrings.text("magnifier.name", table: "Editor", language: locale.identifier)
        default: t(tool.rawValue)
        }
    }

    private func toolHint(_ tool: EditorTool) -> String {
        let hint: String
        switch tool {
        case .magnifier: return RecordingStrings.text("magnifier.hint", table: "Editor", language: locale.identifier)
        case .crop: return t("裁剪 · 拖出需要保留的区域")
        case .select: return RecordingStrings.text("select.hint", table: "Editor", language: locale.identifier)
        case .mask: return RecordingStrings.text("mask.hint", table: "Editor", language: locale.identifier)
        case .number: hint = t("编号 · 单击放置连续编号")
        case .highlighter: return RecordingStrings.text("highlighter.hint", table: "Editor", language: locale.identifier)
        case .highlight: return RecordingStrings.text("highlight.hint", table: "Editor", language: locale.identifier)
        case .text: hint = t("文字 · 在图上输入，拖动边框调整区域，回车换行，⌘↩ 完成")
        default: hint = t(tool.rawValue)
        }
        return hint + "\n" + t("直接拖动可移动标注，按住 ⌥ 可在标注上继续绘制")
    }

    private var optionTool: EditorTool? {
        // The active object can differ from the tool retained for the next stroke.
        guard let mark = activeMark else {
            return brush.tool == .select || brush.tool == .crop ? nil : brush.tool
        }
        switch mark.kind {
        case .image: return nil
        case .magnifier: return .magnifier
        case .rect: return .rect
        case .filledRect: return .filledRect
        case .ellipse: return .ellipse
        case .line: return .line
        case .arrow: return .arrow
        case .text: return .text
        case .number: return .number
        case .pen: return .pen
        case .highlighter: return .highlighter
        case .highlight: return .highlight
        case .solid, .mosaic, .blur: return .mask
        }
    }

    private var maskMode: Binding<EditorMaskMode> {
        Binding(get: {
            activeMark.flatMap { EditorMaskMode(kind: $0.kind) } ?? brush.maskMode
        }, set: { mode in
            if brush.tool == .mask {
                // Drawing auto-selects the last mark. Changing the brush for
                // a new stroke must not weaken the previous redaction.
                selected = nil
                brush.maskMode = mode
            } else if let selected {
                document.changeMask(selected, to: mode, using: brush)
            }
        })
    }

    private var spotlight: EditorMark? {
        document.state.marks.first { $0.kind == .highlight && $0.highlightStyle == .spotlight }
    }

    // All focus areas share one backdrop. Inherit its current strength even
    // after undo, or when switching back from a tinted rectangle.
    private var drawingBrush: EditorBrush {
        var next = brush
        if brush.tool == .highlight, brush.highlightStyle == .spotlight, let spotlight {
            next.highlightOpacity = spotlight.highlightOpacity
        }
        return next
    }

    private var highlightStyle: Binding<EditorHighlightStyle> {
        Binding(get: { activeMark?.highlightStyle ?? brush.highlightStyle }, set: { mode in
            guard optionTool == .highlight else { return }
            if brush.tool == .highlight { brush.highlightStyle = mode }
            if var mark = activeMark {
                mark.highlightStyle = mode
                if mode == .spotlight, let spotlight { mark.highlightOpacity = spotlight.highlightOpacity }
                document.put(mark)
            }
        })
    }

    private func highlightOpacity(for tool: EditorTool) -> Binding<CGFloat> {
        Binding(get: {
            if let mark = activeMark { return mark.highlightOpacity }
            return tool == .highlighter ? brush.highlighterOpacity : drawingBrush.highlightOpacity
        }, set: { amount in
            guard optionTool == tool else { return }
            if brush.tool == tool {
                if tool == .highlighter { brush.highlighterOpacity = amount }
                else { brush.highlightOpacity = amount }
            }
            let isSpotlight = tool == .highlight && highlightStyle.wrappedValue == .spotlight
            if var mark = activeMark ?? (isSpotlight ? spotlight : nil) {
                mark.highlightOpacity = amount
                document.put(mark)
            }
        })
    }

    private var inkBinding: Binding<EditorInk> {
        let value: Binding<EditorInk>
        switch optionTool {
        case .mask: value = $brush.coverInk
        case .highlighter: value = $brush.highlighterInk
        case .highlight: value = $brush.highlightInk
        default: value = $brush.ink
        }
        return Binding(get: { activeMark?.ink ?? value.wrappedValue }, set: { ink in
            if brush.tool == optionTool { value.wrappedValue = ink }
            if var mark = activeMark {
                mark.ink = ink
                if editing != nil { editing = mark } else { document.put(mark) }
            }
        })
    }

    private var textBorderBinding: Binding<Bool> {
        Binding(get: { activeMark?.textBorder ?? brush.textBorder }, set: { enabled in
            guard var mark = activeMark else { brush.textBorder = enabled; return }
            guard case .text = mark.kind else { return }
            mark.textBorder = enabled
            if editing != nil {
                editing = mark
            } else {
                mark.fitLabel(in: document.state.crop)
                document.put(mark)
            }
        })
    }

    private var deleteSelection: (() -> Void)? {
        guard editing == nil, let mark = activeMark else { return nil }
        return {
            document.delete(id: mark.id)
            selected = nil
        }
    }

    @ViewBuilder private func styleBar(_ tool: EditorTool, compact: Bool) -> some View {
        if tool == .highlighter || tool == .highlight {
            EditorHighlightOptions(tool: tool, mode: highlightStyle, ink: inkBinding,
                                   width: weightBinding($brush.highlighterWidth),
                                   opacity: highlightOpacity(for: tool), compact: compact, delete: deleteSelection)
        } else if tool == .mask {
            EditorMaskOptions(mode: maskMode, ink: inkBinding, block: weightBinding($brush.block),
                              blurRadius: weightBinding($brush.blurRadius), compact: compact,
                              delete: deleteSelection)
        } else {
            HStack(spacing: tool == .text ? (compact ? 8 : 10) : (compact ? 10 : 14)) {
                Text(toolName(tool))
                Divider().frame(height: 22)
                EditorPalette(selection: inkBinding)
                sizeControl(for: tool)
                if tool == .text {
                    Toggle(t("边框"), isOn: textBorderBinding)
                        .toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel(t("文字边框")).help(t("用文字颜色绘制外框，复制和导出时保留"))
                }
                if editing != nil {
                    Divider().frame(height: 22)
                    Button { finishText(false) } label: { Image(systemName: "xmark") }
                        .buttonStyle(EditorIconStyle()).accessibilityLabel(t("取消文字")).help(t("取消文字") + "  Esc")
                    Button { finishText(true) } label: { Image(systemName: "checkmark").foregroundStyle(KP.accent) }
                        .buttonStyle(EditorIconStyle()).accessibilityLabel(t("完成文字")).help(t("完成文字") + "  ⌘↩")
                } else if let mark = activeMark, let delete = deleteSelection {
                    Divider().frame(height: 22)
                    if mark.label != nil {
                        Button(t("编辑文字")) { beginText(mark) }.buttonStyle(.plain)
                    }
                    EditorDeleteMark(action: delete).buttonStyle(EditorIconStyle())
                }
            }
            .editorBar(compact: compact)
        }
    }

    @ViewBuilder private func sizeControl(for tool: EditorTool) -> some View {
        switch tool {
        case .magnifier:
            let limit = activeMark.map { EditorMagnifier.limit(for: $0.bounds, in: document.canvas) } ?? 8
            let selection = Binding<CGFloat>(get: { activeMark?.magnifier?.factor ?? brush.magnification }, set: { ratio in
                if let mark = activeMark { document.setMagnification(ratio, for: mark.id) }
                else { brush.magnification = ratio }
            })
            let choices = Set(EditorMagnifier.levels.filter { $0 <= limit } + [selection.wrappedValue]).sorted()
            Picker(RecordingStrings.text("magnifier.factor", table: "Editor", language: locale.identifier), selection: selection) {
                ForEach(choices, id: \.self) { factor in
                    Text("\(Double(factor).formatted(.number.precision(.fractionLength(0...2))))×").tag(factor)
                }
            }
            .fixedSize()
            .help(RecordingStrings.text(limit < 8 ? "magnifier.fit" : "magnifier.hint", table: "Editor", language: locale.identifier))
        case .text:
            EditorSizePicker(name: t("字号"), selection: weightBinding($brush.fontSize),
                             choices: [12, 14, 16, 18, 22, 26, 32, 40, 48, 64, 80])
        case .number:
            let crop = document.state.crop
            let limit = min(crop.width, crop.height) / document.scale
            EditorSizePicker(name: t("直径"), selection: weightBinding($brush.numberSize, limit: limit),
                             choices: [18, 22, 28, 36, 48, 60], limit: limit)
        case .line, .rect, .arrow, .ellipse, .pen:
            EditorSizePicker(name: t("线宽"), selection: weightBinding($brush.width),
                             choices: [1, 2, 3, 4, 5, 6, 8, 10, 12])
        default: EmptyView()
        }
    }

    private func weightBinding(_ value: Binding<CGFloat>, limit: CGFloat = .infinity) -> Binding<CGFloat> {
        Binding(get: {
            if let mark = activeMark { return mark.weight / document.scale }
            return min(value.wrappedValue, limit)
        }, set: { amount in
            if brush.tool == optionTool { value.wrappedValue = amount }
            if var mark = activeMark {
                mark.weight = amount * document.scale
                if editing != nil { editing = mark; return }
                switch mark.kind {
                case .number, .text: mark.fitLabel(in: document.state.crop)
                default: break
                }
                document.put(mark)
            }
        })
    }

    private func footer(_ level: CGFloat) -> some View {
        let size = "\(Int(document.layout.size.width)) × \(Int(document.layout.size.height)) px"
        return ZStack {
            HStack(spacing: 8) {
                zoomControls(level)
                Spacer()
                // Moving a mark changes the style bar, but the next drag still uses the chosen tool.
                if brush.tool == .mask, !document.state.marks.isEmpty, !colorPicking, editing == nil {
                    Text(RecordingStrings.text("mask.overlayHint", table: "Editor", language: locale.identifier))
                        .font(.system(size: 12))
                        .foregroundStyle(KP.muted)
                }
                Button {
                    submit(.pin)
                } label: {
                    KPActionIcon(.pin, size: 17)
                        .frame(width: 34, height: 34)
                        .foregroundStyle(Color.primary)
                }
                .help(t("置顶贴图"))
                .accessibilityLabel(t("置顶贴图"))
            }
            .buttonStyle(EditorIconStyle())
            Label(t("拖出图片"), systemImage: "arrow.up.forward.square")
                .foregroundStyle(KP.muted)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .contentShape(Capsule())
                .help(t("拖出编辑后的 PNG 图片") + " · " + size)
                .accessibilityLabel(t("拖出编辑后的图片") + " · " + size)
                .onDrag { dragProvider() }
        }
        .disabled(document.original == nil)
        .lineLimit(1)
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 14)
    }

    private func zoomControls(_ level: CGFloat) -> some View {
        HStack(spacing: 0) {
            Button { zoom = zoomSteps.last { $0 < level - 0.001 } } label: {
                Image(systemName: "minus").frame(width: 27, height: 27).contentShape(Rectangle())
            }
            .disabled(level <= 0.1)
            .accessibilityLabel(t("缩小")).help(t("缩小"))
            Menu {
                Button(t("适合窗口")) { zoom = nil }
                Button(t("实际像素（100%）")) { zoom = 1 }
                    .keyboardShortcut("1", modifiers: .command)
                Divider()
                ForEach(zoomSteps.filter { $0 != 1 }, id: \.self) { step in
                    Button("\(Int(step * 100))%") { zoom = step }
                }
            } label: {
                Text(zoom == nil ? t("适合窗口") : (level < 0.01 ? "<1%" : "\(Int((level * 100).rounded()))%"))
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .frame(minWidth: 37)
            }
            .menuStyle(.borderlessButton).frame(width: 92)
            .accessibilityLabel(t("缩放比例"))
            .help(RecordingStrings.text("zoom.hint", table: "Editor", language: locale.identifier))
            Button { zoom = zoomSteps.first { $0 > level + 0.001 } } label: {
                Image(systemName: "plus").frame(width: 27, height: 27).contentShape(Rectangle())
            }
            .disabled(level >= 8)
            .accessibilityLabel(t("放大")).help(t("放大"))
        }
        .tint(.primary)
        .buttonStyle(EditorIconStyle())
        .padding(.horizontal, 3)
    }

    private func render() -> NSImage? {
        guard canExport(), !loading else { return nil }
        finishText(true)
        let result = document.flattened()
        if result == nil { renderFailed = true }
        return result
    }

    private func submit(_ action: ImageAction) {
        guard let result = render() else { return }
        if output(result, action) { onDirty(false) }
    }

    /// A drop target receives only a flattened PNG. Recheck access and the
    /// revision before loading to avoid exporting stale pixels after an edit.
    private func dragProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        guard let session = dragSession, canExport(), !loading else { return provider }
        finishText(true)
        let revision = document.state
        provider.suggestedName = "KitPetch.png"
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { complete in
            Task { @MainActor in
                guard session == dragSession, canExport(), editing == nil, revision == document.state else {
                    complete(nil, CocoaError(.fileReadNoPermission))
                    return
                }
                if let image = render(), let data = image.outputPNG() {
                    complete(data, nil)
                } else {
                    complete(nil, CocoaError(.fileReadUnknown))
                }
            }
            return nil
        }
        return provider
    }
}

extension EditorDocument {
    /// Apply a deliberate mode change to just the selected mask, preserving
    /// the original rectangle, solid ink and identity in a single undo step.
    mutating func changeMask(_ id: UUID, to mode: EditorMaskMode, using brush: EditorBrush) {
        guard var mark = state.marks.first(where: { $0.id == id }),
              let old = EditorMaskMode(kind: mark.kind), old != mode else { return }
        var next = brush
        next.tool = .mask
        next.maskMode = mode
        guard let replacement = next.mark(at: mark.a, scale: scale) else { return }
        mark.kind = replacement.kind
        mark.weight = replacement.weight
        put(mark)
    }
}

private extension View {
    func editorBar(compact: Bool) -> some View {
        lineLimit(1)
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, compact ? 15 : 20)
            .frame(height: compact ? 40 : 46)
            .fixedSize()
            .background {
                KPGlass(radius: 23)
                    .shadow(color: .black.opacity(0.11), radius: 5, y: 2)
            }
    }
}

struct EditorHighlightOptions: View {
    @Environment(\.locale) private var locale
    private var t: BackgroundText { BackgroundText(locale) }
    let tool: EditorTool
    @Binding var mode: EditorHighlightStyle
    @Binding var ink: EditorInk
    @Binding var width: CGFloat
    @Binding var opacity: CGFloat
    let compact: Bool
    var delete: (() -> Void)? = nil

    var body: some View {
        let spotlight = tool == .highlight && mode == .spotlight
        let strength = spotlight ? t("压暗程度") : t("不透明度")
        let levels: [CGFloat] = [0.15, 0.25, 0.35, tool == .highlighter ? 0.42 : 0.45, 0.55, 0.65, 0.75, 0.85]
        HStack(spacing: compact ? 8 : 10) {
            if tool == .highlight {
                Picker(t("区域高亮"), selection: $mode) {
                    Text(t("聚光")).tag(EditorHighlightStyle.spotlight)
                    Text(t("色块")).tag(EditorHighlightStyle.tint)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 142)
                .accessibilityLabel(t("区域高亮"))
                .help(t("区域高亮 · 拖动框选，可压暗四周或给框内上色"))
                Divider().frame(height: 22)
            }
            // Keep the mode selector still when switching between spotlight and tint.
            Group {
                if spotlight {
                    Text(t("框内保留原色")).foregroundStyle(.secondary)
                } else {
                    EditorPalette(selection: $ink, highlighting: true)
                }
            }
            .frame(width: EditorPalette.highlightWidth)
            Divider().frame(height: 22)
            if tool == .highlighter {
                EditorSizePicker(name: t("线宽"), selection: $width,
                                 choices: [4, 6, 8, 12, 16, 18, 24, 32, 42, 56, 72, 96])
            }
            Text(strength).frame(width: 60, alignment: .trailing)
            Picker(strength, selection: $opacity) {
                ForEach(Set(levels + [opacity]).sorted(), id: \.self) { level in
                    Text(verbatim: "\(Int((level * 100).rounded()))%").tag(level)
                }
            }
            .labelsHidden().frame(width: 76).accessibilityLabel(strength)
            .help(spotlight ? t("所有聚光区域共用同一压暗程度") : strength)
            if let delete {
                Divider().frame(height: 22)
                EditorDeleteMark(action: delete).buttonStyle(EditorIconStyle())
            }
        }
        .editorBar(compact: compact)
    }
}

struct EditorMaskOptions: View {
    @Environment(\.locale) private var locale
    private var t: BackgroundText { BackgroundText(locale) }
    @Binding var mode: EditorMaskMode
    @Binding var ink: EditorInk
    @Binding var block: CGFloat
    @Binding var blurRadius: CGFloat
    var compact = false
    var delete: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: compact ? 10 : 14) {
            Picker(t("遮盖方式"), selection: $mode) {
                ForEach(EditorMaskMode.allCases, id: \.self) { Text(t($0.rawValue)).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented)
            .frame(width: 234)
            .accessibilityLabel(t("遮盖方式"))
            Divider().frame(height: 22)
            Group {
                switch mode {
                case .solid:
                    EditorPalette(selection: $ink)
                case .mosaic:
                    EditorSizePicker(name: t("色块大小"), selection: $block, choices: [6, 10, 14, 20, 28, 40],
                                     hint: t("敏感信息请用不透明遮盖"))
                case .blur:
                    EditorSizePicker(name: t("模糊半径"), selection: $blurRadius, choices: [3, 5, 9, 14, 20],
                                     hint: t("敏感信息请用不透明遮盖"))
                }
            }
            // Keep all three segments stationary while swapping controls.
            .frame(width: EditorPalette.width)
            if let delete {
                Divider().frame(height: 22)
                EditorDeleteMark(action: delete).buttonStyle(EditorIconStyle())
            }
        }
        .editorBar(compact: compact)
    }
}

private struct EditorDeleteMark: View {
    @Environment(\.locale) private var locale
    private var t: BackgroundText { BackgroundText(locale) }
    let action: () -> Void

    var body: some View {
        Button(role: .destructive, action: action) { Image(systemName: "trash") }
            .help(t("删除标注")).accessibilityLabel(t("删除标注"))
    }
}

struct EditorPalette: View {
    @Environment(\.locale) private var locale
    private var t: BackgroundText { BackgroundText(locale) }
    @Binding var selection: EditorInk
    var highlighting = false
    private static let highlights: [EditorInk] = [.yellow, .green, .blue, .purple, .red, .orange]
    private static let gap: CGFloat = 10
    private static let highlightGap: CGFloat = 5
    private static let swatch: CGFloat = 24
    static let width = CGFloat(EditorInk.standard.count) * (swatch + gap) - gap
    static let highlightWidth = CGFloat(highlights.count) * (swatch + highlightGap) - highlightGap

    var body: some View {
        HStack(spacing: highlighting ? Self.highlightGap : Self.gap) {
            ForEach(highlighting ? Self.highlights : EditorInk.standard, id: \.self) { ink in
                let chosen = selection == ink
                Button { selection = ink } label: {
                    Circle().fill(Color(nsColor: ink.color))
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(Color.gray.opacity(0.3)))
                        .overlay {
                            if chosen {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(ink == .white || ink == .yellow ? Color.black : .white)
                            }
                        }
                        .frame(width: Self.swatch, height: Self.swatch)
                        .overlay(Circle().strokeBorder(chosen ? Color.primary : .clear, lineWidth: 1.4))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(t(ink.rawValue))
                .accessibilityLabel(t(ink.rawValue))
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }
}

private struct EditorSizePicker: View {
    let name: String
    @Binding var selection: CGFloat
    let choices: [CGFloat]
    var limit = CGFloat.infinity
    var hint: String? = nil

    var body: some View {
        let sizes = Set(choices.filter { $0 <= limit } + [selection]).sorted()
        return HStack {
            VStack(alignment: .leading, spacing: 0) {
                Text(name)
                if let hint { Text(hint).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            Picker(name, selection: $selection) {
                ForEach(sizes, id: \.self) { Text("\(Double($0).formatted(.number.precision(.fractionLength(0...1)))) pt").tag($0) }
            }.labelsHidden().frame(width: 92)
        }
    }
}

private struct EditorIconStyle: ButtonStyle {
    var chosen = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @EditorState private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(chosen ? KP.accent : Color.primary)
            .frame(minWidth: 28, minHeight: 28)
            .background(chosen ? KP.accent.opacity(0.14) : Color.primary.opacity(hovering ? 0.09 : 0), in: Capsule())
            .overlay {
                if chosen && (contrast == .increased || differentiate) {
                    Capsule().strokeBorder(Color.primary, lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.63 : 1) : 0.35)
            .onHover { hovering = $0 }
    }
}
