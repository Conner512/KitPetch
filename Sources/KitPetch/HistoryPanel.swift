import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

private typealias HistoryState<Value> = State<Value>

private enum HistoryPalette {
    static let text = KP.color(0x17191F, 0xF7F8FC)
    static let secondarySurface = KP.color(0x172339, 0xFFFFFF).opacity(0.09)
    static let selection = KP.color(0x0577EB, 0x85CBFF)
    static let favorite = KP.color(0xAD6506, 0xFFC461)
}

enum HistoryAction: Equatable {
    case copy, paste, plainText, pasteSingleLine, preview, reveal, delete, save, edit, pin, settings, close, resume
    case pause(HistoryPauseCommand)

    // The file destination is chosen by the user in Finder or another app.
    // Never inject a file paste into a previously focused text field.
    static func primary(for item: ClipRecord) -> Self {
        item.isFile ? .copy : .paste
    }

    static func previewTitle(for item: ClipRecord, in store: HistoryStore) -> String {
        guard item.isFile else { return "预览" }
        if store.ownsRecording(item.id) { return "播放录制" }
        return HistoryRecording.supportsPlayback(item, in: store) ? "播放" : "查看位置"
    }
}

enum HistoryFilter: String, CaseIterable {
    case all = "全部", text = "文本", image = "图片", file = "文件", video = "视频"

    var icon: String {
        switch self {
        case .all: "line.3.horizontal.decrease.circle"
        case .text: "doc.text"
        case .image: "photo"
        case .file: "folder"
        case .video: "video"
        }
    }

    func includes(_ item: ClipRecord) -> Bool {
        switch self {
        case .all: true
        case .text: item.isText
        case .image: item.isImage
        case .file: item.isFile && !item.isVideo
        case .video: item.isVideo || item.includesGIF
        }
    }
}

/// Keep the panel on the same display as its Dock. A short Dock should not
/// force a single narrow column when its display has room for both panes.
struct HistoryPanelLayout {
    static let inset: CGFloat = 12
    static let spacing: CGFloat = 10
    static let rowHeight: CGFloat = 57
    static let rowSpacing: CGFloat = 5
    static let splitThreshold: CGFloat = 500
    static let menuThreshold: CGFloat = 740

    static func panelFrame(docked: CGRect, visible: CGRect) -> CGRect {
        let width = min(visible.width, max(220, visible.width - 24), max(960, min(1080, docked.width)))
        let x = max(visible.minX, min(visible.maxX - width, docked.midX - width / 2))
        return CGRect(x: x, y: docked.minY, width: width, height: docked.height)
    }

    let stacked: Bool
    let list: CGSize
    let preview: CGSize

    init(size: CGSize, header: CGFloat) {
        let width = max(0, size.width - 2 * Self.inset)
        let height = max(0, size.height - header - Self.inset)
        stacked = size.width < Self.splitThreshold
        if stacked {
            let listHeight = min(2 * Self.rowHeight + Self.rowSpacing, (height * 0.36).rounded())
            list = CGSize(width: width, height: listHeight)
            preview = CGSize(width: width, height: max(0, height - listHeight - Self.spacing))
        } else {
            let listWidth = min(368, max(194, (width * 0.35).rounded()))
            list = CGSize(width: listWidth, height: height)
            preview = CGSize(width: width - listWidth - Self.spacing, height: height)
        }
    }

    static func isWebLink(_ text: String) -> Bool {
        (text.hasPrefix("https://") || text.hasPrefix("http://")) &&
        !text.contains(where: { $0.isWhitespace }) && URL(string: text)?.host != nil
    }
}

@MainActor
struct HistoryPanelView: View {
    @ObservedObject var store: HistoryStore
    let targetName: String?
    let paused: Bool
    let enabled: Bool
    var pauseTitle: String = "暂停记录"
    var destination: PasteDestination = .activeApp
    var pasteSelectedText = PassthroughSubject<Void, Never>()
    var plainTextKey: String? = nil
    // Key text by the complete revision, never the UUID alone. Replacing
    // an image in the editor must immediately retire its old OCR text.
    var recognizedText: [ClipRecord: String] = [:]
    var canPasteConfirmedText = false
    var useRecognizedText: (ClipRecord, Bool) -> Void = { _, _ in }
    var requestRecognition: (ClipRecord) -> Void = { _ in }
    var mergeText: ([ClipRecord]) -> Bool = { _ in false }
    @ObservedObject var playback = HistoryInlinePlayback()
    @ViewState var filter: HistoryFilter = .all
    @ViewState var showingTemplates = false
    @ViewState var merging: HistoryTextSelection? = nil
    let perform: (HistoryAction, UUID?) -> Void

    static let headerHeight: CGFloat = 58
    static let inset = HistoryPanelLayout.inset
    static let idealHeight: CGFloat = 440
    @Environment(\.locale) private var locale
    private var l: HistoryLabels { HistoryLabels(locale) }
    @Environment(\.accessibilityReduceTransparency) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    private var opaque: Bool {
        ClipboardGlass.needsSolidBackground(reduceTransparency: reduced, increasedContrast: contrast == .increased)
    }

    private var copiesOnly: Bool { destination == .clipboard || targetName == nil }

    fileprivate enum Focus: Hashable { case search, results, pin }
    @FocusState private var focus: Focus?
    @HistoryState private var query = ""
    @HistoryState private var selection: UUID?
    @HistoryState private var searchText = ""
    @HistoryState private var templateDraft: HistoryTemplateDraft?
    @HistoryState private var invalidMerge = false
    @HistoryState private var mergeSent = false
    private var canPasteToField: Bool { canPasteConfirmedText && !copiesOnly }
    private var filterTitle: String { l.filter(showingTemplates ? nil : filter) }

    var body: some View {
        let rows = results
        let current = rows.first(where: { $0.id == selection }) ?? rows.first
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if let draft = templateDraft, store.isCurrentAndAccessible(draft.item) {
                    HistoryTemplateEditor(draft: draft, store: store) { id in
                        templateDraft = nil
                        if let id {
                            query = ""
                            searchText = ""
                            showingTemplates = true
                            selection = id
                        }
                        focus = .results
                    }
                } else {
                    header(width: geometry.size.width, current: current)
                    if merging != nil {
                        panes(rows, current: current, size: geometry.size)
                    } else if searchText != query {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if rows.isEmpty {
                        empty
                    } else {
                        panes(rows, current: current, size: geometry.size)
                    }
                }
            }
            .modifier(ClipboardGlass(solid: opaque))
            .overlay(alignment: .bottom) {
                if invalidMerge {
                    Text(l("有条目已失效，请重新选择", "Some items expired. Select them again."))
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 14).frame(height: 32)
                        .background(KP.card, in: Capsule())
                        .overlay(Capsule().strokeBorder(KP.muted.opacity(0.4)))
                        .padding(.bottom, Self.inset + 4)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(ClipboardGlass.shape)
            .background(HistoryKeyEvents { event, editing in
                keyDown(event, editing: editing, rows: rows, current: current)
            })
        }
        .tint(KP.accent)
        .foregroundStyle(HistoryPalette.text)
        .buttonStyle(.plain)
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: .results)
        .onAppear {
            focus = .results
            selection = current?.id
        }
        .onChange(of: current) { _, item in
            selection = item?.id
            if playback.current != item { playback.stop() }
        }
        .onChange(of: merging?.isValid(in: store)) { _, valid in
            if valid == false { invalidateMerge() }
        }
        .onChange(of: templateDraft.map { store.isCurrentAndAccessible($0.item) }) { _, valid in
            if valid == false {
                templateDraft = nil
                focus = .results
            }
        }
        .onReceive(pasteSelectedText) { _ in
            guard templateDraft == nil, merging == nil else { return }
            guard focus != .search, let current, searchText == query else {
                perform(.plainText, nil)
                return
            }
            execute(.plainText, item: current)
        }
        .task(id: query) {
            // Avoid a full history search on every keystroke. While waiting,
            // never allow Return to send a result belonging to an older query.
            if !query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            if searchText != query {
                searchText = query
                selection = nil
            }
        }
    }

    private var results: [ClipRecord] {
        guard query == searchText else { return [] }
        if showingTemplates {
            return query.isEmpty ? store.templates : store.templates.filter { store.matches($0.id, query: query) }
        }
        if filter == .all && query.isEmpty { return store.records }
        return store.records.filter {
            filter.includes($0) && (query.isEmpty || store.matches($0.id, query: query))
        }
    }

    private func show(_ type: HistoryFilter?) {
        playback.stop()
        if let type { filter = type }
        showingTemplates = type == nil
        selection = nil
        focus = .results
    }

    // The keyboard cursor follows the visible results. Only explicit user
    // choices affect the ordered list, including items hidden by a search.
    private func toggleMerge(_ item: ClipRecord) {
        guard !mergeSent, var draft = merging else { return }
        guard draft.isValid(in: store) else { invalidateMerge(); return }
        if draft.toggle(item, in: store) {
            merging = draft
            invalidMerge = false
            selection = item.id
            focus = .results
        }
    }

    private func invalidateMerge() {
        merging?.clear()
        invalidMerge = true
    }

    private func cancelMerge() {
        merging = nil
        invalidMerge = false
        focus = .results
    }

    private func submitMerge() {
        guard !mergeSent, let draft = merging, !draft.records.isEmpty else { return }
        guard draft.isValid(in: store) else { invalidateMerge(); return }
        // The controller owns dismissal and any paste failure feedback.
        mergeSent = mergeText(draft.records)
    }

    private func filterMenu(showTitle: Bool) -> some View {
        Menu {
            Picker(l("筛选", "Filter"), selection: Binding<HistoryFilter?>(
                get: { showingTemplates ? nil : filter }, set: { show($0) }
            )) {
                ForEach(HistoryFilter.allCases, id: \.self) { type in
                    Label(l.filter(type), systemImage: type.icon).tag(Optional(type))
                }
                Label(l.filter(nil), systemImage: "star").tag(nil as HistoryFilter?)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: showingTemplates ? "star.fill" : filter.icon)
                    .font(.system(size: 16))
                if showTitle { Text(filterTitle) }
            }
            .foregroundStyle(HistoryPalette.text)
            .frame(minWidth: 22, minHeight: 30)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
        .tint(HistoryPalette.text)
        .accessibilityLabel(l("筛选历史", "Filter history")).accessibilityValue(filterTitle)
    }

    private func header(width: CGFloat, current: ClipRecord?) -> some View {
        let tiny = width < 320
        let compact = width < HistoryPanelLayout.menuThreshold
        return HStack(spacing: tiny ? 2 : 10) {
            search(compact: compact, tiny: tiny)
                .frame(maxWidth: compact ? .infinity : min(320, width * 0.32))
            if compact {
                filterMenu(showTitle: width >= 410)
                    .help(hints(current: current))
            } else {
                filters(width: min(width * 0.46, l.chinese ? 342 : 398)).help(hints(current: current))
                Spacer(minLength: 0)
            }
            if merging != nil {
                Button(action: cancelMerge) {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark")
                        if !tiny { Text(l("取消", "Cancel")) }
                    }
                    .frame(minWidth: 30, minHeight: 30).contentShape(Rectangle())
                }
                .help(l("取消多选（Esc）", "Cancel selection (Esc)"))
                .accessibilityLabel(l("取消多选", "Cancel selection"))
                .accessibilityIdentifier("history.cancelMerge")
            } else {
                if !showingTemplates {
                    Button {
                        merging = HistoryTextSelection()
                        focus = .results
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "checklist").font(.system(size: 15, weight: .medium))
                            if !compact { Text(l("多选", "Select")) }
                        }
                        .padding(.horizontal, compact ? 0 : 9)
                        .frame(minWidth: 30, minHeight: 30)
                        .background(compact ? .clear : HistoryPalette.secondarySurface, in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .help(l("多选文本，按选择顺序换行合并", "Join text items in selection order, one per line"))
                    .accessibilityLabel(l("多选文本", "Select text items")).accessibilityIdentifier("history.select")
                }
                pauseControl(compact: width < 900)
                Button { perform(.settings, nil) } label: {
                    Image(systemName: "gearshape").font(.system(size: 16, weight: .medium))
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }
                .help(l("设置", "Settings")).accessibilityLabel(l("设置", "Settings"))
                .accessibilityIdentifier("history.settings")
            }
        }
        .font(.system(size: 13, weight: .medium))
        .lineLimit(1)
        .padding(.horizontal, tiny ? 8 : Self.inset + 2)
        .frame(height: Self.headerHeight)
    }

    @ViewBuilder private func pauseControl(compact: Bool) -> some View {
        let status = HStack(spacing: 5) {
            Image(systemName: enabled ? "play.fill" : "pause.fill")
            if !compact { Text(enabled ? l("已暂停", "Paused") : l("已关闭", "Off")) }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(KP.accent)
        .padding(.horizontal, compact ? 0 : 9)
        .frame(minWidth: 30, minHeight: 30)
        .background(KP.highlight, in: Capsule())
        if enabled {
            Menu {
                ForEach(HistoryPauseCommand.choices(paused: paused), id: \.self) { choice in
                    if choice == .indefinite { Divider() }
                    Button(l.pause(choice)) { perform(.pause(choice), nil) }
                    if choice == .resume { Divider() }
                }
            } label: {
                if paused { status }
                else {
                    Image(systemName: "pause.fill").font(.system(size: 14, weight: .medium))
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .tint(paused ? KP.accent : HistoryPalette.text)
            .frame(minWidth: 30, minHeight: 30).fixedSize()
            .help(pauseTitle).accessibilityLabel(pauseTitle)
        } else {
            Button { perform(.settings, nil) } label: { status }
                .accessibilityLabel(l("记录已关闭，前往设置", "History is off. Open Settings."))
                .help(l("记录已关闭，前往设置", "History is off. Open Settings."))
        }
    }

    private func filters(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(HistoryFilter.allCases, id: \.self) { type in
                segment(l.filter(type), active: !showingTemplates && filter == type) { show(type) }
            }
            segment(l.filter(nil), active: showingTemplates) { show(nil) }
                .help(l("查看收藏的纯文本模板", "Show favorite text templates"))
        }
        .padding(2)
        .frame(width: width, height: 32)
        .background(HistoryPalette.secondarySurface, in: Capsule())
    }

    private func segment(_ label: String, active: Bool, select: @escaping () -> Void) -> some View {
        Button(action: select) {
            Text(verbatim: label)
                .font(.system(size: l.chinese ? 14 : 12, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? KP.color(0x075EC5, 0xFFFFFF) : HistoryPalette.text)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background {
                    if active {
                        Capsule().fill(KP.color(0xFFFFFF, 0x59647B))
                            .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                            .overlay(Capsule().strokeBorder(contrast == .increased ? KP.muted : .clear))
                    }
                }
                .contentShape(Capsule())
        }
        .accessibilityAddTraits(active ? [.isSelected] : [])
    }

    private func search(compact: Bool, tiny: Bool = false) -> some View {
        HStack(spacing: 6) {
            if !tiny || (query.isEmpty && focus != .search) {
                Image(systemName: "magnifyingglass").foregroundStyle(KP.muted)
                    .accessibilityHidden(true)
            }
            TextField(l("搜索历史", "Search history"), text: $query,
                      prompt: Text(tiny ? "" : compact ? l("搜索", "Search") : showingTemplates ? l("搜索名称或内容", "Search name or content") : l("搜索历史", "Search history")).foregroundColor(KP.muted))
                .textFieldStyle(.plain)
                .focused($focus, equals: .search)
                .onSubmit { focus = .results }
                .accessibilityLabel(showingTemplates ? l("搜索模板名称或内容", "Search template name or content") : l("搜索历史", "Search history"))
            if !query.isEmpty {
                Button { query = ""; focus = .search } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(KP.muted)
                }
                .accessibilityLabel(l("清除搜索", "Clear search"))
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, compact ? 8 : 11)
        .frame(maxWidth: .infinity, minHeight: 32)
        .background(HistoryPalette.secondarySurface, in: Capsule())
        .overlay(Capsule().strokeBorder(focus == .search ? KP.accent : contrast == .increased ? KP.muted : .clear,
                                        lineWidth: focus == .search ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { focus = .search }
        .help(l("搜索历史（⌘F）", "Search history (⌘F)"))
    }

    private func commands(for item: ClipRecord) -> HistoryCommands {
        HistoryCommands(store: store, item: item, l: l, playback: playback, copiesOnly: copiesOnly || item.isFile,
                        canPasteText: canPasteToField, ocr: recognition(for: item),
                        favorite: { editTemplate(item) },
                        useOCR: { sendRecognizedText(item, paste: $0) },
                        showLocation: {
                            guard store.isCurrentAndAccessible(item), !store.ownsRecording(item.id) else { return }
                            playback.stop()
                            perform(.preview, item.id)
                        },
                        action: { execute($0, item: item) })
    }

    private func panes(_ rows: [ClipRecord], current: ClipRecord?, size: CGSize) -> some View {
        let layout = HistoryPanelLayout(size: size, header: Self.headerHeight)
        let axis = layout.stacked
            ? AnyLayout(VStackLayout(spacing: HistoryPanelLayout.spacing))
            : AnyLayout(HStackLayout(spacing: HistoryPanelLayout.spacing))
        return axis {
            Group {
                if searchText != query {
                    ProgressView().controlSize(.small)
                } else if rows.isEmpty {
                    Button(l("清除搜索和筛选", "Reset search and filters")) {
                        query = ""
                        show(.all)
                    }
                    .foregroundStyle(KP.accent)
                } else {
                    list(rows, current: current?.id)
                }
            }
            .frame(width: layout.list.width, height: layout.list.height)
            .clipped()
            Group {
                if let merging {
                    mergePreview(merging, width: layout.preview.width)
                } else if let current, store.isCurrentAndAccessible(current) {
                    HistoryInspector(commands: commands(for: current), pinFocused: $focus,
                                     width: layout.preview.width, focus: { focus = .results })
                        .id(current)
                } else {
                    Color.clear
                }
            }
            .frame(width: layout.preview.width, height: layout.preview.height)
            .background(KP.card.opacity(opaque ? 1 : 0.84), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(contrast == .increased ? KP.muted : HistoryPalette.text.opacity(0.08))
                .allowsHitTesting(false))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .padding(.horizontal, Self.inset).padding(.bottom, Self.inset)
    }

    private func list(_ rows: [ClipRecord], current: UUID?) -> some View {
        ScrollViewReader { reader in
            ScrollView(.vertical) {
                LazyVStack(spacing: HistoryPanelLayout.rowSpacing) {
                    ForEach(rows) { item in
                        if store.isCurrentAndAccessible(item) {
                            let canRecognize = merging == nil && enabled && !paused && item.isImage
                            HistoryRow(commands: commands(for: item), current: current == item.id,
                                       merging: merging != nil, position: merging?.position(of: item)) {
                                if merging != nil {
                                    toggleMerge(item)
                                } else {
                                    focus = .results
                                    selection = item.id
                                }
                            }
                            .task(id: canRecognize ? item : nil) {
                                if canRecognize && store.isCurrentAndAccessible(item) {
                                    requestRecognition(item)
                                }
                            }
                            .id(item.id)
                        }
                    }
                }
            }
            .scrollIndicators(.automatic)
            .onChange(of: current, initial: true) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
        .accessibilityIdentifier("history.results")
    }

    private func mergePreview(_ draft: HistoryTextSelection, width: CGFloat) -> some View {
        let count = draft.records.count
        let title = canPasteToField ? l("合并粘贴", "Merge & Paste") : l("合并复制", "Merge & Copy")
        let hint = l("按选择顺序换行合并", "Join in selection order, one item per line")
        return VStack(spacing: 0) {
            Text(hint)
                .font(.system(size: 13, weight: .medium)).foregroundStyle(KP.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 12)
            if count == 0 {
                Text(l("从历史中选择多段文本", "Select text items from history"))
                    .foregroundStyle(KP.muted).padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(draft.records.enumerated()), id: \.element.id) { index, item in
                            if store.isCurrentAndAccessible(item), let text = store.textPreview(item.id) {
                                HStack(alignment: .top, spacing: 8) {
                                    Text(verbatim: String(index + 1)).monospacedDigit().foregroundStyle(KP.accent)
                                    Text(verbatim: text).lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
                                    Button { toggleMerge(item) } label: {
                                        Image(systemName: "minus.circle").foregroundStyle(KP.muted)
                                            .frame(width: 24, height: 20).contentShape(Rectangle())
                                    }
                                    .accessibilityLabel(l("取消选择第 \(index + 1) 项", "Deselect item \(index + 1)"))
                                }
                                .padding(.horizontal, 14)
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            Divider()
            HStack {
                Spacer(minLength: 0)
                Button(action: submitMerge) {
                    Text("\(title)  \(count)")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14).frame(height: 32)
                        .foregroundStyle(count > 0 ? .white : KP.muted)
                        .background(count > 0 ? KP.selection : HistoryPalette.secondarySurface, in: Capsule())
                        .contentShape(Capsule())
                }
                .disabled(count == 0 || mergeSent || !draft.isValid(in: store))
                .accessibilityIdentifier("history.merge")
                .help(canPasteToField ? hint : l("合并复制后用 ⌘V 粘贴", "Press ⌘V to paste after copying"))
                if width < 270 { Spacer(minLength: 0) }
            }
            .padding(.horizontal, 12).frame(height: 54)
        }
    }

    func recognition(for item: ClipRecord) -> String? {
        guard merging == nil, enabled && !paused, item.isImage, store.isCurrentAndAccessible(item),
              let text = recognizedText[item], !text.isEmpty else { return nil }
        return text
    }

    func sendRecognizedText(_ item: ClipRecord, paste: Bool) {
        guard !paste || canPasteToField, recognition(for: item) != nil else { return }
        useRecognizedText(item, paste)
    }

    private func editTemplate(_ item: ClipRecord) {
        guard merging == nil else { return }
        guard store.isCurrentAndAccessible(item), item.isText else { return }
        let existing = store.templateID(for: item.id).flatMap { store.record($0) }
        templateDraft = HistoryTemplateDraft(item: existing ?? item)
    }

    private var empty: some View {
        VStack(spacing: 10) {
            if showingTemplates && query.isEmpty {
                Image(systemName: "star").font(.title2).foregroundStyle(KP.muted)
                Text(l("还没有收藏", "No favorites yet")).fontWeight(.medium)
                Text(l("在文本预览中点星标，为常用文字命名。", "Choose the star in a text preview to save a template."))
                    .font(.callout).foregroundStyle(KP.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                Button(l("查看文本", "Show Text")) { show(.text) }.foregroundStyle(KP.accent)
            } else if filter == .video && query.isEmpty && enabled && !paused {
                Image(systemName: filter.icon).font(.title2).foregroundStyle(KP.muted)
                Text(l("还没有视频", "No videos yet")).fontWeight(.medium)
                Text(l("完成录屏或从访达复制视频后，会显示在这里。", "Record your screen or copy videos in Finder to see them here."))
                    .font(.callout).foregroundStyle(KP.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                if !store.records.isEmpty {
                    Button(l("查看全部", "Show All")) { filter = .all }.foregroundStyle(KP.accent)
                }
            } else if !query.isEmpty || !store.records.isEmpty || (filter != .all && enabled && !paused) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(KP.muted)
                Text(l("没有匹配的记录", "No matching items"))
                Button(l("清除搜索和筛选", "Reset search and filters")) {
                    query = ""
                    if !showingTemplates { show(.all) } else { focus = .results }
                }
                .foregroundStyle(KP.accent)
            } else if paused || !enabled {
                Image(systemName: "pause.circle").font(.title).foregroundStyle(KP.muted)
                Text(enabled ? l("记录已暂停", "History paused") : l("剪贴板历史已关闭", "Clipboard history is off")).fontWeight(.medium)
                Text(l("开启后，新复制的文字、图片、录制和文件位置会保存在这台 Mac 上。", "New text, images, recordings and file locations will be stored on this Mac."))
                    .font(.callout).foregroundStyle(KP.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                Button(enabled ? l("恢复记录", "Resume History") : l("开启历史记录", "Enable History")) { perform(.resume, nil) }
                    .buttonStyle(KPPrimaryButtonStyle())
            } else {
                Image(systemName: "clipboard").font(.title).foregroundStyle(KP.muted)
                Text(l("复制文字、图片、录制或文件后，记录会出现在这里。", "Copy text, images, recordings or files to see them here."))
                    .foregroundStyle(KP.muted).multilineTextAlignment(.center).padding(.horizontal, 16)
            }
        }
        .font(.system(size: 14))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Keep shortcut help on the filter controls without a visible destination label.
    private func hints(current: ClipRecord?) -> String {
        var hints = [String]()
        if focus == .search {
            hints.append(l("Tab  选择结果", "Tab  Select result"))
        } else if let current {
            if current.isFile {
                hints += [current.isVideo ? l("↩ 或 ⌘C  复制视频", "↩ or ⌘C  Copy video") : l("↩ 或 ⌘C  复制文件", "↩ or ⌘C  Copy file"),
                          l("空格  ", "Space  ") + commands(for: current).previewTitle,
                          l("⌘R  在访达中显示", "⌘R  Show in Finder")]
            } else if focus == .pin && current.isImage {
                hints.append(l("↩  置顶贴图", "↩  Pin image"))
            } else {
                hints += [copiesOnly ? l("↩  复制", "↩  Copy") : l("↩  粘贴", "↩  Paste"), l("空格  预览", "Space  Preview")]
                if !copiesOnly {
                    hints.append(l("⌘C  仅复制", "⌘C  Copy only"))
                    if current.isText, let plainTextKey {
                        hints.append(plainTextKey + l("  纯文本粘贴", "  Paste as Plain Text"))
                    }
                }
            }
        } else {
            hints.append(l("⌘F  搜索历史", "⌘F  Search history"))
        }
        return (hints + [l("Esc  关闭", "Esc  Close")]).joined(separator: "    ·    ")
    }

    private func execute(_ action: HistoryAction, item: ClipRecord) {
        guard merging == nil, templateDraft == nil, query == searchText, store.isCurrentAndAccessible(item) else { return }
        if action == .preview, item.isFile, case .files(let urls) = store.content(item.id),
           let recording = HistoryRecording(item: item, urls: urls, store: store) {
            // A context menu may belong to a row other than the selection.
            selection = item.id
            focus = .results
            playback.toggle(recording, in: store)
            return
        }
        if action == .delete, item.isTemplate {
            templateDraft = HistoryTemplateDraft(item: item, removing: true)
            return
        }
        perform(action, item.id)
    }

    private func keyDown(_ event: NSEvent, editing: Bool, rows: [ClipRecord], current: ClipRecord?) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.keyCode
        if templateDraft != nil {
            guard key == 53 && modifiers.isEmpty else { return false }
            templateDraft = nil
            focus = .results
            return true
        }
        if key == 53 && modifiers.isEmpty {
            if !event.isARepeat {
                if merging != nil { cancelMerge() }
                else { perform(.close, nil) }
            }
            return true
        }
        if modifiers == .command && key == 3 { focus = .search; return true } // ⌘F
        if key == 48 && (modifiers.isEmpty || modifiers == .shift) {
            if editing || focus == .search {
                focus = .results
            } else if merging == nil && focus == .results && modifiers.isEmpty,
                      let current, current.isImage && store.isCurrentAndAccessible(current) {
                focus = .pin
            } else {
                focus = .search
            }
            return true
        }
        guard !editing && focus != .search, let current else { return false }
        if modifiers == .command && key == 8 {
            if !event.isARepeat { execute(.copy, item: current) }
            return true
        }
        if modifiers == .command && key == 15 && current.isFile { // ⌘R
            if !event.isARepeat { execute(.reveal, item: current) }
            return true
        }
        guard modifiers.isEmpty else { return false }
        switch key {
        case 123, 124, 125, 126:
            let direction = (key == 123 || key == 126) ? -1 : 1
            let index = rows.firstIndex(where: { $0.id == current.id }) ?? 0
            selection = rows[max(0, min(rows.count - 1, index + direction))].id
            focus = .results
        case 36, 76, 49:
            guard !event.isARepeat else { return true }
            if merging != nil {
                toggleMerge(current)
            } else if focus == .pin && current.isImage {
                execute(.pin, item: current)
            } else {
                execute(key == 49 ? .preview : .primary(for: current), item: current)
            }
        case 51, 117:
            if !event.isARepeat { execute(.delete, item: current) }
        default: return false
        }
        return true
    }
}

// The inspector keeps media metadata separate from the fixed action row.
struct HistoryCardDetail: PreferenceKey {
    static let defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) {
        value = value ?? nextValue()
    }
}

/// Both the result row and the inspector target this exact revision. In
/// particular, an open context menu must never act on a newer selection.
@MainActor
private struct HistoryCommands {
    let store: HistoryStore
    let item: ClipRecord
    let l: HistoryLabels
    let playback: HistoryInlinePlayback
    let copiesOnly: Bool
    let canPasteText: Bool
    let ocr: String?
    let favorite: () -> Void
    let useOCR: (Bool) -> Void
    let showLocation: () -> Void
    let action: (HistoryAction) -> Void

    var isFavorite: Bool {
        item.isTemplate || (item.isText && store.templateID(for: item.id) != nil)
    }

    var favoriteTitle: String {
        isFavorite ? l("重命名收藏", "Rename Favorite") : l("收藏为模板", "Save as Template")
    }

    var singleLineTitle: String {
        canPasteText ? l("去换行粘贴", "Paste on One Line") : l("去换行复制", "Copy on One Line")
    }

    var primaryTitle: String { copiesOnly ? l("复制", "Copy") : l("粘贴", "Paste") }

    var isPlaying: Bool { playback.current == item && playback.playing }
    var previewTitle: String { isPlaying ? l("暂停播放", "Pause") : l.preview(item, in: store) }
    var previewIcon: String {
        guard HistoryRecording.supportsPlayback(item, in: store) else { return "eye" }
        return isPlaying ? "pause.fill" : "play.fill"
    }

    var hint: String {
        let title = previewTitle
        return l("双击\(primaryTitle) · 空格\(title) · ⌘C 仅复制",
                 "Double-click to \(primaryTitle.lowercased()) · Space \(title) · ⌘C Copy")
    }

    var kind: String {
        if item.isTemplate { return l("文本模板", "Template") }
        if item.isVideo { return l("视频", "Video") }
        if item.includesGIF { return l("动图", "GIF") }
        if item.isFile { return l("文件", "File") }
        if item.isImage { return item.source == "KitPetch" ? l("截图", "Screenshot") : l("图片", "Image") }
        return l("文本", "Text")
    }

    var source: String { l.source(item.source) }

    func primary() { action(.primary(for: item)) }

    @ViewBuilder var menu: some View {
        if !copiesOnly { Button(l("粘贴", "Paste")) { action(.paste) } }
        Button(l("复制", "Copy")) { action(.copy) }
        Button(previewTitle) { action(.preview) }
        if item.isFile {
            if !store.ownsRecording(item.id), HistoryRecording.supportsPlayback(item, in: store) {
                Button(l("查看位置", "View Location"), action: showLocation)
            }
            Button(l("在访达中显示", "Show in Finder")) { action(.reveal) }
        }
        if item.isText {
            Divider()
            Button(copiesOnly ? l("纯文本复制", "Copy as Plain Text") : l("纯文本粘贴", "Paste as Plain Text")) { action(.plainText) }
            Button(singleLineTitle) { action(.pasteSingleLine) }
            Button(favoriteTitle, action: favorite)
        }
        if item.isImage {
            Divider()
            if ocr != nil {
                if canPasteText { Button(l("粘贴图片中的文字", "Paste Recognized Text")) { useOCR(true) } }
                Button(l("复制文字", "Copy Text")) { useOCR(false) }
                Divider()
            }
            Button(l("编辑", "Edit")) { action(.edit) }
            Button(l("保存", "Save")) { action(.save) }
            Button(l("置顶贴图", "Pin Image")) { action(.pin) }
        }
        Divider()
        Button(item.isTemplate ? l("移除收藏", "Remove Favorite") : l("删除历史记录", "Delete History Item"),
               role: .destructive) { action(.delete) }
    }
}

private struct HistoryAge: View {
    let item: ClipRecord
    let l: HistoryLabels

    var body: some View {
        TimelineView(.everyMinute) { time in
            Text(l.age(item.date, now: time.date))
                .font(.system(size: 11.5)).foregroundStyle(KP.muted)
                .help(item.date.formatted(date: .abbreviated, time: .standard))
        }
        .fixedSize()
    }
}

@MainActor
private struct HistoryRow: View {
    let commands: HistoryCommands
    let current: Bool
    let merging: Bool
    let position: Int?
    let select: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @HistoryState private var hovered = false

    private var item: ClipRecord { commands.item }
    private var l: HistoryLabels { commands.l }
    private var eligible: Bool { item.isText && !item.isTemplate }
    private var selected: Bool { merging ? position != nil : current }

    var body: some View {
        Group {
            if merging {
                Button(action: select) { line }
                    .disabled(!eligible)
                    .help(eligible ? l("选择或取消选择", "Toggle selection") : l("仅支持历史文本", "Only text history can be selected"))
                    .accessibilityValue(position.map { l("第 \($0) 项", "Selection \($0)") } ?? l("未选中", "Not selected"))
            } else {
                draggableLine
                    .onTapGesture(perform: select)
                    .simultaneousGesture(TapGesture(count: 2).onEnded { commands.primary() })
                    .contextMenu { commands.menu }
                    .accessibilityAction { select() }
                    .accessibilityAction(named: Text(commands.primaryTitle)) { commands.primary() }
                    .help(commands.hint)
            }
        }
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("history.row.\(item.id)")
    }

    @ViewBuilder private var draggableLine: some View {
        if item.isFile {
            line
        } else {
            line.onDrag { HistoryDrag.provider(for: item, store: commands.store) } preview: {
                Label(commands.kind, systemImage: item.isImage ? "photo" : "doc.text")
                    .padding(12).background(KP.card, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var line: some View {
        let text = commands.store.textPreview(item.id)
        let link = text.map(HistoryPanelLayout.isWebLink) ?? false
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(spacing: 9) {
            if merging {
                if let position {
                    Text(verbatim: String(position))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.white).frame(width: 23, height: 23)
                        .background(KP.selection, in: Circle())
                } else {
                    Image(systemName: eligible ? "circle" : "minus.circle").font(.system(size: 18))
                        .foregroundStyle(KP.muted).frame(width: 23)
                }
            } else {
                badge(link: link).frame(width: 34, height: 34).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if selected && differentiate && !merging {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).accessibilityHidden(true)
                    }
                    Text(verbatim: title(text)).font(.system(size: 13.5, weight: .medium))
                        .truncationMode(item.isFile ? .middle : .tail)
                    if commands.isFavorite {
                        Image(systemName: "star.fill").font(.system(size: 11)).foregroundStyle(HistoryPalette.favorite)
                            .accessibilityLabel(l("已收藏", "Favorite"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 3) {
                    Text(verbatim: commands.source).font(.system(size: 11.5)).foregroundStyle(KP.muted)
                    Spacer(minLength: 0)
                    HistoryAge(item: item, l: l)
                }
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 9)
        .frame(height: HistoryPanelLayout.rowHeight)
        .background(selected ? KP.highlight : hovered ? HistoryPalette.secondarySurface : .clear, in: shape)
        .overlay(shape.strokeBorder(selected ? HistoryPalette.selection : current ? KP.muted : .clear,
                                    lineWidth: contrast == .increased ? 2 : 1).allowsHitTesting(false))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func title(_ text: String?) -> String {
        if item.isTemplate, let name = commands.store.templateName(item.id) { return name }
        if item.isFile, case .files(let urls) = commands.store.content(item.id), let first = urls.first {
            return FileReferences.name(first) + (urls.count > 1 ? " +\(urls.count - 1)" : "")
        }
        let title = (text ?? commands.ocr)?.prefix(220).split(whereSeparator: \.isNewline).first
        let trimmed = title?.trimmingCharacters(in: .whitespaces)
        return trimmed.flatMap { $0.isEmpty ? nil : $0 } ?? commands.kind
    }

    @ViewBuilder private func badge(link: Bool) -> some View {
        if item.isImage {
            HistoryThumbnail(item: item, store: commands.store).id(item)
        } else {
            let symbol = item.includesGIF ? "photo.stack" : item.isVideo ? "video" : item.isFile ? "doc" : link ? "link" : "text.alignleft"
            let color = (item.isVideo || item.includesGIF) ? KP.color(0x6749B6, 0xC3A9FF) : item.isFile ? KP.color(0xAD602B, 0xFFB784) :
                link ? KP.accent : KP.color(0x116E68, 0x8DE1D5)
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium)).foregroundStyle(color)
                .frame(width: 34, height: 34)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        }
    }
}

@MainActor
private struct HistoryInspector: View {
    let commands: HistoryCommands
    let pinFocused: FocusState<HistoryPanelView.Focus?>.Binding
    let width: CGFloat
    let focus: () -> Void
    @HistoryState private var reading = false
    @HistoryState private var detail: String?
    private var l: HistoryLabels { commands.l }
    private var item: ClipRecord { commands.item }
    private var store: HistoryStore { commands.store }
    private var small: Bool { width < 390 }
    private var tiny: Bool { width < 260 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text(verbatim: store.templateName(item.id) ?? commands.kind)
                    .font(.system(size: 13, weight: .semibold))
                if !tiny {
                    Text(verbatim: commands.source).foregroundStyle(KP.muted)
                }
                if !small, let detail {
                    Text(verbatim: "· " + detail).foregroundStyle(KP.muted)
                }
                Spacer(minLength: 0)
                HistoryAge(item: item, l: l)
            }
            .lineLimit(1).font(.system(size: 12))
            .padding(.horizontal, 16).frame(height: 40)
            Group {
                if reading, let text = commands.ocr {
                    textView(text)
                } else if item.isFile {
                    HistoryFilePreview(item: item, store: store, playback: commands.playback,
                                       primary: commands.primary) { commands.action(.preview) }
                } else {
                    preview
                        .contentShape(Rectangle())
                        .onTapGesture(perform: focus)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { commands.primary() })
                        .onDrag { HistoryDrag.provider(for: item, store: store) } preview: {
                            Label(commands.kind, systemImage: item.isImage ? "photo" : "doc.text")
                                .padding(12).background(KP.card, in: RoundedRectangle(cornerRadius: 10))
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contextMenu { commands.menu }
            .help(commands.hint)
            .padding(.bottom, 8)
            .accessibilityIdentifier("history.preview")
            if commands.ocr != nil { ocrActions }
            Divider()
            actions
        }
        .onPreferenceChange(HistoryCardDetail.self) { detail = $0 }
        .onChange(of: commands.ocr) { _, value in if value == nil { reading = false } }
        .accessibilityIdentifier("history.inspector")
    }

    @ViewBuilder private var preview: some View {
        if item.isImage {
            HistoryThumbnail(item: item, store: store, large: true).id(item)
                .padding(.horizontal, 12)
        } else if let text = store.textPreview(item.id) {
            textView(text)
        } else {
            Text(l("预览暂不可用", "Preview unavailable")).foregroundStyle(KP.muted)
        }
    }

    private func textView(_ text: String) -> some View {
        let url = !reading && HistoryPanelLayout.isWebLink(text)
        return ScrollView(.vertical) {
            Text(verbatim: text)
                .underline(url)
                .foregroundStyle(url ? KP.accent : HistoryPalette.text)
                .font(.system(size: small ? 14 : 16))
                .lineSpacing(5)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.horizontal, 16).padding(.vertical, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var ocrActions: some View {
        HStack(spacing: 6) {
            tool(reading ? "photo" : "text.viewfinder", reading ? l("查看原图", "Image") : l("查看文字", "Text"),
                 id: "ocr", label: !tiny) { reading.toggle() }
            Spacer(minLength: 0)
            if commands.canPasteText {
                tool("doc.on.clipboard", l("粘贴文字", "Paste Text"), id: "ocrPaste", label: !small) { commands.useOCR(true) }
            }
            tool("doc.on.doc", l("复制文字", "Copy Text"), id: "ocrCopy", label: !small) { commands.useOCR(false) }
        }
        .foregroundStyle(KP.accent)
        .padding(.horizontal, tiny ? 6 : 12).padding(.bottom, 8)
    }

    private func tool(_ icon: String, _ title: String, id: String,
                      label: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 14, weight: .medium))
                if label { Text(verbatim: title).font(.system(size: 12.5, weight: .medium)) }
            }
            .lineLimit(1)
            .padding(.horizontal, label ? 10 : 0)
            .frame(minWidth: tiny ? 27 : 32, minHeight: 30)
            .background(HistoryPalette.secondarySurface, in: Capsule())
            .contentShape(Capsule())
        }
        .help(title).accessibilityLabel(title).accessibilityIdentifier("history." + id)
    }

    private var actions: some View {
        HStack(spacing: tiny ? 4 : 6) {
            if item.isText {
                tool(commands.isFavorite ? "star.fill" : "star", commands.favoriteTitle, id: "favorite", perform: commands.favorite)
                    .foregroundStyle(commands.isFavorite ? HistoryPalette.favorite : HistoryPalette.text)
                tool("text.line.first.and.arrowtriangle.forward", commands.singleLineTitle,
                     id: "singleLine", label: width >= 430) { commands.action(.pasteSingleLine) }
                if !small {
                    tool("textformat", commands.copiesOnly ? l("纯文本复制", "Copy as Plain Text") : l("纯文本粘贴", "Paste as Plain Text"),
                         id: "plain") { commands.action(.plainText) }
                }
            } else if item.isImage {
                tool("pencil", l("编辑", "Edit"), id: "edit") { commands.action(.edit) }
                if !tiny {
                    tool("square.and.arrow.down", l("保存", "Save"), id: "save") { commands.action(.save) }
                }
                tool("pin", l("置顶贴图", "Pin Image"), id: "pin") { commands.action(.pin) }
                    .focusable().focused(pinFocused, equals: .pin)
            } else {
                tool("folder", l("在访达中显示", "Show in Finder"), id: "finder", label: !small) { commands.action(.reveal) }
            }
            if !small || item.isFile {
                tool(commands.previewIcon, commands.previewTitle, id: "look") { commands.action(.preview) }
            }
            Menu {
                commands.menu
            } label: {
                Image(systemName: "ellipsis").font(.body.bold())
                    .frame(width: 26, height: 28).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .tint(HistoryPalette.text)
            .help(l("更多操作", "More Actions")).accessibilityLabel(l("更多操作", "More Actions"))
            Spacer(minLength: 0)
            if !commands.copiesOnly && !tiny {
                tool("doc.on.doc", l("复制", "Copy"), id: "copy", label: width >= 500) { commands.action(.copy) }
            }
            Button(action: commands.primary) {
                HStack(spacing: 6) {
                    Text(commands.primaryTitle)
                    if !tiny { Image(systemName: "return").font(.system(size: 11)) }
                }
                .lineLimit(1).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white).padding(.horizontal, tiny ? 9 : 14)
                .frame(height: 32).background(KP.selection, in: Capsule())
                .contentShape(Capsule())
            }
            .help(commands.hint).accessibilityIdentifier("history.primary")
        }
        .padding(.horizontal, tiny ? 7 : 12).frame(height: 54)
    }
}

@MainActor
private struct HistoryFilePreview: View {
    @Environment(\.locale) private var locale
    private var l: HistoryLabels { HistoryLabels(locale) }
    let item: ClipRecord
    let store: HistoryStore
    let playback: HistoryInlinePlayback
    let primary: () -> Void
    let preview: () -> Void

    var body: some View {
        Group {
            if store.isCurrentAndAccessible(item), case .files(let urls) = store.content(item.id),
               let first = urls.first {
                if let recording = HistoryRecording(item: item, urls: urls, store: store) {
                    HistoryRecordingCard(recording: recording, store: store, playback: playback,
                                         primary: primary, preview: preview)
                        .id(item)
                } else {
                    Group {
                        if urls.count == 1 {
                            single(first)
                                .preference(key: HistoryCardDetail.self, value: fileType(first))
                        } else {
                            multiple(urls)
                                .preference(key: HistoryCardDetail.self, value: item.isVideo ? l("视频", "Video") : l("文件", "Files"))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture(count: 2).onEnded { primary() })
                }
            } else {
                Text(l("预览暂不可用", "Preview unavailable")).foregroundStyle(KP.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 12)
        .clipped()
    }

    private func fileType(_ url: URL) -> String {
        if url.hasDirectoryPath { return l("文件夹", "Folder") }
        let ext = url.pathExtension.uppercased()
        if ext.isEmpty || ext.count > 10 { return l("文件", "File") }
        if item.isVideo { return ext + l(" 视频", " video") }
        return ext + (ext == "PDF" ? l(" 文档", " document") : l(" 文件", " file"))
    }

    @ViewBuilder private func icon(_ url: URL, size: CGFloat) -> some View {
        if item.isVideo {
            HistoryVideoFormatBadge(url: url, compact: size < 32)
        } else {
            HistoryFileIcon(url: url, size: size)
        }
    }

    private func single(_ url: URL) -> some View {
        VStack(spacing: 6) {
            icon(url, size: 42)
            Text(verbatim: FileReferences.name(url))
                .font(.system(size: 14, weight: .medium))
                .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
        }
        .help(url.path)
        .accessibilityHint(FileReferences.location(url))
    }

    private func multiple(_ urls: [URL]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: item.isVideo ? "video" : "doc.on.doc").accessibilityHidden(true)
                Text(item.isVideo ? l("\(urls.count) 个视频", "\(urls.count) videos") : l("\(urls.count) 个项目", "\(urls.count) items"))
                Spacer(minLength: 0)
                if urls.count > 3 { Text(l("另有 \(urls.count - 3) 项", "+\(urls.count - 3) more")).fontWeight(.regular) }
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(KP.muted)
            ForEach(0..<min(3, urls.count), id: \.self) { index in
                let url = urls[index]
                HStack(spacing: 8) {
                    icon(url, size: 23)
                    Text(verbatim: FileReferences.name(url))
                        .font(.system(size: 13, weight: .medium))
                        .truncationMode(.middle)
                }
                .help(url.path)
            }
        }
        .lineLimit(1)
    }
}

private struct HistoryThumbnail: View {
    @Environment(\.locale) private var locale
    private var l: HistoryLabels { HistoryLabels(locale) }
    let item: ClipRecord
    let store: HistoryStore
    var large = false
    @HistoryState private var thumbnail: (revision: ClipRecord, image: NSImage)?
    @HistoryState private var dimensions: String?
    @HistoryState private var failed = false

    var body: some View {
        Group {
            if let thumbnail, thumbnail.revision == item, store.isCurrentAndAccessible(item) {
                Image(nsImage: thumbnail.image).renderingMode(.original).resizable().interpolation(.high).scaledToFit()
            } else if failed {
                Image(systemName: "photo").foregroundStyle(KP.muted)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KP.background)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(KP.line, lineWidth: 0.7))
        .accessibilityLabel(failed ? l("预览暂不可用", "Preview unavailable") : l("图片预览", "Image preview"))
        .task(id: item) {
            guard store.isCurrentAndAccessible(item) else { return }
            let loaded = await store.loadThumbnail(item.id)
            guard !Task.isCancelled, store.isCurrentAndAccessible(item) else { return }
            thumbnail = loaded.map { (item, $0) }
            failed = loaded == nil
            // Start with the bounded thumbnail used in the list. Only a
            // settled inspector may request higher definition. Never cache
            // full-size pixels or reuse a previous revision after redaction.
            guard large, loaded != nil else { return }
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard let pixels = await store.loadPreviewPixels(item),
                  let image = await HistoryPreviewSampler.shared.fit(pixels),
                  !Task.isCancelled, store.isCurrentAndAccessible(item) else { return }
            dimensions = "\(pixels.width) × \(pixels.height)"
            thumbnail = (item, NSImage(cgImage: image, size: .zero))
        }
        .preference(key: HistoryCardDetail.self, value: dimensions)
        .onDisappear {
            dimensions = nil
            // Lazy stacks retain state for offscreen rows. Let the store's
            // bounded cache decide which thumbnails are kept in memory.
            thumbnail = nil
            failed = false
        }
    }
}

/// One raster at a time. The largest 2× inspector on a 1080 pt panel
/// needs at most 1400 pixels, even for a long scrolling screenshot.
private actor HistoryPreviewSampler {
    static let shared = HistoryPreviewSampler()
    func fit(_ source: CGImage) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let scale = 1400 / CGFloat(max(source.width, source.height))
        guard scale < 1 else { return source }
        let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(source.height) * scale).rounded()))
        let rgb = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: rgb ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

/// Dragging exports a single representation. Defer reading until the drop
/// target requests it. Check the exact revision again in case the record
/// expired, changed or was deleted during the drag.
enum HistoryDrag {
    @MainActor
    static func provider(for item: ClipRecord, store: HistoryStore) -> NSItemProvider {
        let result = NSItemProvider()
        guard !item.isFile, store.isCurrentAndAccessible(item) else { return result }
        let type: UTType = item.isImage ? .png : .utf8PlainText
        let load: @MainActor @Sendable () -> Data? = {
            guard store.isCurrentAndAccessible(item), let content = store.content(item.id) else { return nil }
            switch content {
            case .text(let text): return Data(text.utf8)
            case .image(let data): return data
            case .files: return nil
            }
        }
        result.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { complete in
            Task { @MainActor in
                if let data = load() { complete(data, nil) }
                else { complete(nil, CocoaError(.fileReadNoPermission)) }
            }
            return nil
        }
        return result
    }
}

// A local monitor only handles keys routed to this panel. Field editing,
// composition and shortcuts in other windows never become history actions.
struct HistoryKeyEvents: NSViewRepresentable {
    let handler: (NSEvent, Bool) -> Bool

    func makeNSView(context: Context) -> Observer {
        Observer(frame: .zero)
    }

    func updateNSView(_ view: Observer, context: Context) {
        view.handler = handler
    }

    final class Observer: NSView {
        var handler: ((NSEvent, Bool) -> Bool)?
        private var monitor: Any?

        func consume(_ event: NSEvent, in panel: NSWindow) -> Bool {
            guard event.type == .keyDown, window === panel, !panel.ignoresMouseEvents, panel.isKeyWindow,
                  panel.attachedSheet == nil, NSApp.modalWindow == nil || NSApp.modalWindow === panel
            else { return false }
            // A local key event can retain a stale window number after the
            // originating window closes, or point at a non-key overlay. Only
            // the active key panel may recover it, never another input window.
            if let target = event.window, target !== panel {
                guard NSApp.isActive, NSApp.keyWindow === panel,
                      !target.isVisible || !target.canBecomeKey else { return false }
            }
            let field = panel.firstResponder as? NSTextInputClient
            guard field?.hasMarkedText() != true else { return false }
            return handler?(event, panel.firstResponder is NSTextView) == true
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if let prior = window as? KeyPanel, prior.historyKeyObserver === self { prior.historyKeyObserver = nil }
            super.viewWillMove(toWindow: newWindow)
            guard let newWindow else { return }
            (newWindow as? KeyPanel)?.historyKeyObserver = self
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak newWindow] event in
                guard let self, let newWindow else { return event }
                return consume(event, in: newWindow) ? nil : event
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

/// File history uses type artwork only. No thumbnail requests or file reads.
struct HistoryFileIcon: View {
    let url: URL
    let size: CGFloat

    private var badge: (String, Color)? {
        let ext = url.pathExtension.lowercased()
        guard !url.hasDirectoryPath, ext != "app", (1...5).contains(ext.count),
              ext.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }) else { return nil }
        let color: Color
        switch ext {
        case "pdf": color = Color(red: 0.82, green: 0.16, blue: 0.20)
        case "xls", "xlsx", "csv", "numbers", "ods": color = Color(red: 0.04, green: 0.51, blue: 0.27)
        case "zip", "rar", "7z", "tar", "gz": color = Color(red: 0.53, green: 0.35, blue: 0.20)
        case "ppt", "pptx", "key": color = Color(red: 0.79, green: 0.30, blue: 0.06)
        default:
            color = UTType(filenameExtension: ext)?.conforms(to: .image) == true
                ? Color(red: 0.42, green: 0.29, blue: 0.80) : Color(red: 0.03, green: 0.39, blue: 0.80)
        }
        return (ext.uppercased(), color)
    }

    var body: some View {
        Image(nsImage: FileReferences.icon(for: url))
            .renderingMode(.original).resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size)
            .overlay(alignment: .bottomLeading) {
                if let (ext, color) = badge {
                    Text(verbatim: ext)
                        .font(.system(size: max(7, size * 0.20), weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.70)
                        .padding(.horizontal, max(1, size * 0.066))
                        .frame(maxWidth: size * 0.88, minHeight: max(9, size * 0.31))
                        .background(color, in: RoundedRectangle(cornerRadius: size * 0.066))
                        .padding(.bottom, size * 0.11)
                }
            }
            .accessibilityHidden(true)
    }
}

struct HistoryTemplateDraft {
    let item: ClipRecord
    var removing = false

    func apply(in store: HistoryStore, name value: String) -> UUID? {
        guard !removing, store.isCurrentAndAccessible(item), item.isText else { return nil }
        guard let name = HistoryStore.validTemplateName(value) else { return nil }
        if item.isTemplate { return store.renameTemplate(item.id, name: name) ? item.id : nil }
        return store.saveTemplate(item.id, name: name)
    }
}

/// Inline in the same key panel so naming a template never sends focus to
/// a different window or changes the application's saved paste destination.
@MainActor
struct HistoryTemplateEditor: View {
    let draft: HistoryTemplateDraft
    let store: HistoryStore
    let dismiss: (UUID?) -> Void
    @HistoryState private var name = ""
    @HistoryState private var failed = false
    @FocusState private var editing: Bool

    init(draft: HistoryTemplateDraft, store: HistoryStore, dismiss: @escaping (UUID?) -> Void) {
        self.draft = draft
        self.store = store
        self.dismiss = dismiss
        _name = State(initialValue: store.templateName(draft.item.id) ?? "")
    }

    @Environment(\.locale) private var locale
    private var l: HistoryLabels { HistoryLabels(locale) }

    private var title: String {
        if draft.removing { return l("移除收藏？", "Remove Favorite?") }
        return draft.item.isTemplate ? l("重命名收藏", "Rename Favorite") : l("收藏为模板", "Save as Template")
    }

    private var problem: String? {
        if failed {
            return draft.removing ? l("未能移除，请重试", "Couldn’t remove. Try again.") : l("未能保存，请重试", "Couldn’t save. Try again.")
        }
        if draft.removing || name.isEmpty { return nil }
        return HistoryStore.validTemplateName(name) == nil
            ? l("请输入 1 至 80 字的单行名称", "Enter 1–80 characters on a single line.") : nil
    }

    private func commit() {
        if draft.removing {
            guard draft.item.isTemplate, store.isCurrentAndAccessible(draft.item),
                  store.removeTemplate(draft.item.id) else { failed = true; return }
            dismiss(nil)
        } else if HistoryStore.validTemplateName(name) != nil {
            if let id = draft.apply(in: store, name: name) { dismiss(id) }
            else { failed = true }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: draft.removing ? "star.slash" : "star.fill")
                .font(.system(size: 16, weight: .semibold))
            if draft.removing {
                Text(verbatim: name).lineLimit(2).fontWeight(.medium)
                Text(l("移除后无法恢复。普通历史记录不受影响。", "This can’t be undone. History items will stay in place."))
                    .font(.callout).foregroundStyle(KP.muted).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: store.textPreview(draft.item.id) ?? "")
                    .font(.callout).lineLimit(2).foregroundStyle(KP.muted)
                TextField(l("模板名称", "Template Name"), text: $name)
                    .font(.system(size: 14))
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10).frame(height: 34)
                    .background(KP.card, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(editing ? KP.accent : KP.line))
                    .focused($editing)
                    .onChange(of: name) { _, _ in failed = false }
                    .onSubmit(commit)
                    .accessibilityLabel(l("模板名称", "Template Name"))
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(Color.red) }
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                Button(l("取消", "Cancel")) { dismiss(nil) }
                    .frame(minWidth: 54, minHeight: 30).contentShape(Capsule())
                if draft.removing {
                    Button(l("移除", "Remove"), role: .destructive, action: commit)
                        .foregroundStyle(Color.red)
                        .frame(width: 64, height: 32).background(Color.red.opacity(0.12), in: Capsule())
                } else {
                    Button(l("保存", "Save"), action: commit).buttonStyle(KPPrimaryButtonStyle())
                        .disabled(HistoryStore.validTemplateName(name) == nil)
                }
            }
        }
        .frame(maxWidth: 380, alignment: .leading)
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { editing = !draft.removing }
    }
}

