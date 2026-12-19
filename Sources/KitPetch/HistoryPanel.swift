import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

private typealias HistoryState<Value> = State<Value>

private enum HistoryPalette {
    static let text = KP.color(0x17191F, 0xF7F8FC)
    static let secondarySurface = KP.color(0x172339, 0xFFFFFF).opacity(0.09)
    static let selection = KP.color(0x0577EB, 0x85CBFF)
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
        return store.ownsRecording(item.id) ? "播放录制" : "查看位置"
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
        case .video: item.isVideo
        }
    }
}

// A short Dock still needs room to select a whole card and reach its actions.
enum HistoryPanelLayout {
    static let inset: CGFloat = 12
    static let spacing: CGFloat = 8
    static let minimumCardWidth: CGFloat = 196
    static let menuThreshold = 2 * (minimumCardWidth + inset) + spacing

    static let maximumColumns = 6
    static let preferredCardWidth: CGFloat = 224

    // Keep two usable columns on a compact Dock. On wide Docks share the
    // entire row between at most six cards, including their inter-card gaps.
    static func columns(panelWidth: CGFloat) -> Int {
        guard panelWidth >= menuThreshold else { return 1 }
        let available = panelWidth - 2 * inset + spacing
        return Int(min(CGFloat(maximumColumns), max(2, available / (preferredCardWidth + spacing))))
    }

    static func cardWidth(panelWidth: CGFloat) -> CGFloat {
        let usable = max(0, panelWidth - 2 * inset)
        let count = columns(panelWidth: panelWidth)
        // Keep a hint of the next item on Docks too narrow for two cards.
        if count == 1 { return min(270, usable) }
        return (usable + spacing) / CGFloat(count) - spacing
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
    @ViewState var filter: HistoryFilter = .all
    @ViewState var showingTemplates = false
    @ViewState var merging: HistoryTextSelection? = nil
    let perform: (HistoryAction, UUID?) -> Void

    static let headerHeight: CGFloat = 58
    static let inset = HistoryPanelLayout.inset
    static let idealHeight: CGFloat = headerHeight + 240 + inset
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
    private var filterTitle: String { showingTemplates ? "收藏" : filter.rawValue }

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
                    if let merging {
                        mergeHeader(width: geometry.size.width, count: merging.records.count)
                    } else {
                        header(width: geometry.size.width, current: current)
                    }
                    if searchText != query {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if rows.isEmpty {
                        empty
                    } else {
                        cards(rows, current: current?.id, size: geometry.size)
                    }
                }
            }
            .modifier(ClipboardGlass(solid: opaque))
            .overlay(alignment: .bottom) {
                if invalidMerge {
                    Text("有条目已失效，请重新选择")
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
        .onChange(of: current?.id) { _, id in selection = id }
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

    private func mergeHeader(width: CGFloat, count: Int) -> some View {
        let tiny = width < 350
        let compact = width < 720
        let title = canPasteToField ? "合并粘贴" : "合并复制"
        let hint = canPasteToField ? "按选择顺序换行，粘贴到 " + (targetName ?? "") : "按选择顺序换行，复制后用 ⌘V 粘贴"
        return HStack(spacing: tiny ? 4 : compact ? 8 : 12) {
            if compact {
                filterMenu(showTitle: width >= 420)
            } else {
                filters(width: min(336, width * 0.42))
            }
            if width >= 940 {
                Text(verbatim: hint).font(.system(size: 13)).foregroundStyle(KP.muted)
                Spacer(minLength: 0)
            }
            search(compact: compact, tiny: width < 300)
                .frame(width: compact ? nil : min(200, width * 0.22))
            if !compact && width < 940 { Spacer(minLength: 0) }
            Button(action: cancelMerge) {
                Group {
                    if tiny { Image(systemName: "xmark").frame(width: 26) }
                    else { Text("取消").padding(.horizontal, 8) }
                }
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .fixedSize().help("取消多选（Esc）").accessibilityLabel("取消多选")
            Button(action: submitMerge) {
                HStack(spacing: 5) {
                    Text(title)
                    Text(verbatim: String(count))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .padding(.horizontal, 4).frame(minWidth: 19, minHeight: 19)
                        .background(.white.opacity(0.22), in: Capsule())
                }
                .font(.system(size: tiny ? 12 : 13, weight: .semibold))
                .padding(.leading, tiny ? 8 : 13).padding(.trailing, tiny ? 6 : 9)
                .frame(height: 32)
                .foregroundStyle(count > 0 ? .white : KP.muted)
                .background(count > 0 ? KP.accent : HistoryPalette.secondarySurface, in: Capsule())
                .contentShape(Capsule())
            }
            .fixedSize().disabled(count == 0 || mergeSent)
            .accessibilityLabel("\(title)，已选 \(count) 项")
            .help(hint)
        }
        .lineLimit(1)
        .padding(.horizontal, tiny ? 8 : Self.inset + 2)
        .frame(height: Self.headerHeight)
    }

    private func filterMenu(showTitle: Bool) -> some View {
        Menu {
            Picker("筛选", selection: Binding<HistoryFilter?>(
                get: { showingTemplates ? nil : filter }, set: { show($0) }
            )) {
                ForEach(HistoryFilter.allCases, id: \.self) { type in
                    Label(type.rawValue, systemImage: type.icon).tag(Optional(type))
                }
                Label("收藏", systemImage: "star").tag(nil as HistoryFilter?)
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
        .accessibilityLabel("筛选历史").accessibilityValue(filterTitle)
    }

    private func header(width: CGFloat, current: ClipRecord?) -> some View {
        let compact = width < 790
        let iconOnly = width < 560
        let useMenu = width < HistoryPanelLayout.menuThreshold
        let shortcutHelp = hints(current: current)
        return HStack(spacing: width < 260 ? 4 : compact ? 8 : 16) {
            if useMenu {
                filterMenu(showTitle: width >= 300).help("筛选历史 · \(filterTitle)\n\(shortcutHelp)")
            } else {
                filters(width: min(336, width * 0.50)).help(shortcutHelp)
            }
            if width >= 900 {
                actionHint(current: current).help(shortcutHelp)
            }
            if !compact { Spacer(minLength: 0) }
            search(compact: width < 520)
                .frame(width: compact ? nil : min(228, width * 0.23))
            HStack(spacing: width < 260 ? 0 : 5) {
                if !showingTemplates {
                    Button {
                        merging = HistoryTextSelection()
                        focus = .results
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "checklist").font(.system(size: 16, weight: .medium))
                            if !iconOnly { Text("多选").font(.system(size: 13, weight: .medium)) }
                        }
                        .padding(.horizontal, iconOnly ? 0 : 9)
                        .frame(minWidth: 30, minHeight: 30)
                        .background(iconOnly ? .clear : HistoryPalette.secondarySurface, in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .help("多选文本，按选择顺序换行合并").accessibilityLabel("多选文本")
                }
                pauseControl(compact: compact)
                Button { perform(.settings, nil) } label: {
                    Image(systemName: "gearshape").font(.system(size: 16, weight: .medium))
                        .frame(width: 30, height: 30).contentShape(Rectangle())
                }
                .help("设置").accessibilityLabel("设置")
            }
            .fixedSize()
        }
        .lineLimit(1)
        .padding(.horizontal, width < 260 ? 8 : Self.inset + 2)
        .frame(height: Self.headerHeight)
    }

    @ViewBuilder private func pauseControl(compact: Bool) -> some View {
        let status = HStack(spacing: 5) {
            Image(systemName: enabled ? "play.fill" : "pause.fill")
            if !compact { Text(enabled ? "已暂停" : "已关闭") }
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
                    Button(choice.rawValue) { perform(.pause(choice), nil) }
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
                .accessibilityLabel("记录已关闭，前往设置")
                .help("记录已关闭，前往设置")
        }
    }

    private func filters(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(HistoryFilter.allCases, id: \.self) { type in
                segment(type.rawValue, active: !showingTemplates && filter == type) { show(type) }
            }
            segment("收藏", active: showingTemplates) { show(nil) }
                .help("查看收藏的纯文本模板")
        }
        .padding(2)
        .frame(width: width, height: 32)
        .background(HistoryPalette.secondarySurface, in: Capsule())
    }

    private func segment(_ label: String, active: Bool, select: @escaping () -> Void) -> some View {
        Button(action: select) {
            Text(verbatim: label)
                .font(.system(size: 14, weight: active ? .semibold : .medium))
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
            TextField("搜索历史", text: $query,
                      prompt: Text(tiny ? "" : compact ? "搜索" : showingTemplates ? "搜索名称或内容" : "搜索历史").foregroundColor(KP.muted))
                .textFieldStyle(.plain)
                .focused($focus, equals: .search)
                .onSubmit { focus = .results }
                .accessibilityLabel(showingTemplates ? "搜索模板名称或内容" : "搜索历史")
            if !query.isEmpty {
                Button { query = ""; focus = .search } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(KP.muted)
                }
                .accessibilityLabel("清除搜索")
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
        .help("搜索历史（⌘F）")
    }

    private func cards(_ rows: [ClipRecord], current: UUID?, size: CGSize) -> some View {
        let height = max(0, size.height - Self.headerHeight - Self.inset)
        let width = HistoryPanelLayout.cardWidth(panelWidth: size.width)
        return ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: HistoryPanelLayout.spacing) {
                    ForEach(rows) { item in
                        if store.isCurrentAndAccessible(item) {
                            let position = merging?.position(of: item)
                            let canRecognize = merging == nil && enabled && !paused && item.isImage
                            HistoryCard(
                                store: store, item: item, selected: merging == nil ? item.id == current : position != nil,
                                merging: merging != nil, position: position, cursor: item.id == current && focus == .results,
                                copiesOnly: copiesOnly || item.isFile,
                                ocr: recognition(for: item), canPasteText: canPasteToField,
                                useOCR: { sendRecognizedText(item, paste: $0) },
                                favorite: { editTemplate(item) },
                                pinFocused: $focus, select: {
                                    if merging != nil {
                                        toggleMerge(item)
                                    } else {
                                        focus = .results
                                        selection = item.id
                                    }
                                }, action: { action in
                                    execute(action, item: item)
                                }
                            )
                            .frame(width: width, height: height)
                            .task(id: canRecognize ? item : nil) {
                                if canRecognize && store.isCurrentAndAccessible(item) {
                                    requestRecognition(item)
                                }
                            }
                            .id(item.id)
                        }
                    }
                }
                .padding(.bottom, Self.inset)
                .background(HistoryWheelEvents())
            }
            .padding(.horizontal, Self.inset)
            .scrollIndicators(.automatic)
            .onChange(of: current, initial: true) { _, id in
                if let id { reader.scrollTo(id) }
            }
            .onChange(of: size.width) { _, _ in
                if let current { reader.scrollTo(current) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                Text("还没有收藏").fontWeight(.medium)
                Text("在文本卡片中点星标，为常用文字命名。")
                    .font(.callout).foregroundStyle(KP.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                Button("查看文本") { show(.text) }.foregroundStyle(KP.accent)
            } else if filter == .video && query.isEmpty && enabled && !paused {
                Image(systemName: filter.icon).font(.title2).foregroundStyle(KP.muted)
                Text("还没有视频").fontWeight(.medium)
                Text("完成录屏或从访达复制视频后，会显示在这里。")
                    .font(.callout).foregroundStyle(KP.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                if !store.records.isEmpty {
                    Button("查看全部") { filter = .all }.foregroundStyle(KP.accent)
                }
            } else if !query.isEmpty || !store.records.isEmpty || (filter != .all && enabled && !paused) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(KP.muted)
                Text("没有匹配的记录")
                Button("清除搜索和筛选") {
                    query = ""
                    if !showingTemplates { show(.all) } else { focus = .results }
                }
                .foregroundStyle(KP.accent)
            } else if paused || !enabled {
                Image(systemName: "pause.circle").font(.title).foregroundStyle(KP.muted)
                Text(enabled ? "记录已暂停" : "剪贴板历史已关闭").fontWeight(.medium)
                Text(enabled
                     ? "恢复后，将记录新复制的文字、图片、录制和文件位置。"
                     : "开启后，新复制的文字、图片、录制和文件位置会保存在这台 Mac 上。")
                    .font(.callout).foregroundStyle(KP.muted)
                    .multilineTextAlignment(.center).padding(.horizontal, 20)
                Button(enabled ? "恢复记录" : "开启历史记录") { perform(.resume, nil) }
                    .buttonStyle(KPPrimaryButtonStyle())
            } else {
                Image(systemName: "clipboard").font(.title).foregroundStyle(KP.muted)
                Text("复制文字、图片、录制或文件后，记录会出现在这里。")
                    .foregroundStyle(KP.muted).multilineTextAlignment(.center).padding(.horizontal, 16)
            }
        }
        .font(.system(size: 14))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // The active action and destination share the toolbar. Keep longer
    // keyboard help on hover, without requiring a separate row or a popover.
    private func actionHint(current: ClipRecord?) -> some View {
        let key: String
        let action: String
        if focus == .search {
            (key, action) = ("⇥", "选择结果")
        } else if current == nil {
            (key, action) = ("⌘F", "搜索历史")
        } else if current?.isVideo == true {
            (key, action) = ("↩", "复制视频")
        } else if current?.isFile == true {
            (key, action) = ("↩", "复制文件")
        } else if focus == .pin && current?.isImage == true {
            (key, action) = ("↩", "置顶贴图")
        } else {
            (key, action) = ("↩", copiesOnly ? "复制" : "粘贴到 " + (targetName ?? ""))
        }
        return Text(verbatim: "\(key)  \(action)")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(KP.muted)
            .truncationMode(.tail)
            .frame(maxWidth: 172, alignment: .leading)
    }

    private func hints(current: ClipRecord?) -> String {
        var hints = [String]()
        if focus == .search {
            hints.append("Tab  选择结果")
        } else if let current {
            if current.isFile {
                hints += [current.isVideo ? "↩ 或 ⌘C  复制视频" : "↩ 或 ⌘C  复制文件",
                          "空格  " + HistoryAction.previewTitle(for: current, in: store),
                          "⌘R  在访达中显示"]
            } else if focus == .pin && current.isImage {
                hints.append("↩  置顶贴图")
            } else {
                hints += [copiesOnly ? "↩  复制" : "↩  粘贴", "空格  预览"]
                if !copiesOnly {
                    hints.append("⌘C  仅复制")
                    if current.isText, let plainTextKey {
                        hints.append("\(plainTextKey)  纯文本粘贴")
                    }
                }
            }
        } else {
            hints.append("⌘F  搜索历史")
        }
        return (hints + ["Esc  关闭"]).joined(separator: "    ·    ")
    }

    private func execute(_ action: HistoryAction, item: ClipRecord) {
        guard merging == nil, store.isCurrentAndAccessible(item) else { return }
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

// A preview can describe the item without moving or resizing its contents
// when keyboard navigation replaces this label with card actions.
struct HistoryCardDetail: PreferenceKey {
    static let defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) {
        value = value ?? nextValue()
    }
}

@MainActor
private struct HistoryCard: View {
    let store: HistoryStore
    let item: ClipRecord
    let selected: Bool
    let merging: Bool
    let position: Int?
    let cursor: Bool
    let copiesOnly: Bool
    let ocr: String?
    let canPasteText: Bool
    let useOCR: (Bool) -> Void
    let favorite: () -> Void
    let pinFocused: FocusState<HistoryPanelView.Focus?>.Binding
    let select: () -> Void
    let action: (HistoryAction) -> Void

    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @HistoryState private var hovered = false
    @HistoryState private var detail: String?
    @HistoryState private var reading: ClipRecord?
    private var showsText: Bool { selected && reading == item && ocr != nil }
    private var canMerge: Bool { item.isText && !item.isTemplate }

    private var screenshot: Bool { item.isImage && item.source == "KitPetch" }
    private var kind: String {
        if item.isTemplate { return "文本模板" }
        if item.isVideo { return "视频" }
        if item.isFile { return "文件" }
        return item.isImage ? (screenshot ? "截图" : "图片") : "文本"
    }
    private var source: String {
        if screenshot { return kind }
        if item.isTemplate { return store.templateName(item.id) ?? kind }
        if item.source == "KitPetch" {
            if item.isVideo { return "屏幕录制" }
            if store.ownsRecording(item.id) { return "录制动图" }
            return kind
        }
        return ClipboardSource.displayLabel(item.source)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            if merging {
                mergeCard
            } else if showsText, let ocr {
                metadata
                ScrollView(.vertical) {
                    Text(verbatim: ocr)
                        .font(.system(size: 13)).lineSpacing(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 10)
            } else {
                VStack(spacing: 0) {
                    metadata
                    if item.isFile {
                        // A single NSItemProvider cannot represent a multi-file selection faithfully.
                        HistoryFilePreview(item: item, store: store) {
                            select()
                            action(.preview)
                        }
                    } else {
                        preview
                            .contentShape(Rectangle())
                            .onDrag {
                                HistoryDrag.provider(for: item, store: store)
                            } preview: {
                                Label(kind, systemImage: item.isImage ? "photo" : "doc.text")
                                    .padding(12).background(KP.card, in: RoundedRectangle(cornerRadius: 10))
                            }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: select)
                .simultaneousGesture(TapGesture(count: 2).onEnded { action(.primary(for: item)) })
                .help(copiesOnly ? "双击复制 · 空格" + HistoryAction.previewTitle(for: item, in: store)
                                 : "双击粘贴 · 空格预览 · ⌘C 仅复制")
                .accessibilityAction { select(); action(.primary(for: item)) }
            }
            if !merging {
                // A sibling of the image's single/double-click area so a text
                // command can never also trigger a paste of the image itself.
                if let ocr, !selected {
                    recognitionSummary(ocr)
                } else if selected {
                    if ocr != nil {
                        recognitionActions
                    } else if item.isText {
                        Button { action(.pasteSingleLine) } label: {
                            Text(verbatim: singleLineTitle)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(KP.accent)
                                .frame(maxWidth: .infinity, minHeight: 26)
                                .background(KP.highlight, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .padding(.horizontal, 12).padding(.top, 4)
                        .help("仅本次去掉回车和换行，保留空格和原始记录")
                    }
                    toolbar.frame(height: Self.toolbarHeight)
                } else if item.isImage {
                    // Avoid repeating the source as a caption on every screenshot.
                    Color.clear.frame(height: 12).contentShape(Rectangle()).onTapGesture(perform: select)
                } else {
                    Text(verbatim: detail ?? kind)
                        .font(.system(size: 12.5))
                        .lineLimit(1).foregroundStyle(KP.muted)
                        .padding(.horizontal, 15)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: Self.toolbarHeight)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: select)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onPreferenceChange(HistoryCardDetail.self) { detail = $0 }
        .background(KP.color(0xFCFDFF, 0x202532).opacity(solid || contrast == .increased ? 1 : 0.97))
        .clipShape(shape)
        .overlay(shape.strokeBorder(
            selected ? HistoryPalette.selection : contrast == .increased ? KP.muted :
                hovered || (merging && cursor) ? KP.muted.opacity(0.6) : HistoryPalette.text.opacity(0.10),
            lineWidth: selected ? (contrast == .increased ? 2.5 : 1.7) : 1
        ).allowsHitTesting(false))
        .onHover { hovered = $0 }
        .onChange(of: selected) { _, isSelected in if !isSelected { reading = nil } }
        .contextMenu { if !merging { menu } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(kind)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // Keep the drag source, media controls, context actions and double-click
    // paste gesture out of the hierarchy while selecting text.
    private var mergeCard: some View {
        Button(action: select) {
            VStack(spacing: 0) {
                metadata
                if item.isFile {
                    Image(systemName: item.isVideo ? "video" : "doc")
                        .font(.system(size: 32)).foregroundStyle(KP.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    preview
                }
                HStack {
                    Text(canMerge ? kind : "\(kind) · 不可选")
                    Spacer(minLength: 0)
                    if canMerge { ageLabel }
                }
                .font(.system(size: 12.5)).foregroundStyle(KP.muted)
                .padding(.horizontal, 15)
                .frame(height: 40)
            }
            .contentShape(Rectangle())
        }
        .disabled(!canMerge)
        .help(canMerge ? selected ? "取消选择" : "选择文本" : "仅支持可访问的历史文本")
        .accessibilityValue(position.map { "第 \($0) 项" } ?? (canMerge ? "未选中" : "不可选"))
    }

    private var ageLabel: some View {
        TimelineView(.everyMinute) { timeline in
            Text(age(at: timeline.date))
                .font(.system(size: 12))
                .foregroundStyle(KP.muted)
                .help(item.date.formatted(date: .abbreviated, time: .standard))
        }
        .fixedSize()
    }

    private var sourceSymbol: String {
        if item.isTemplate { return "star.fill" }
        if screenshot { return "viewfinder" }
        if item.isFile {
            if store.ownsRecording(item.id) {
                return item.isVideo ? "video" : "photo.stack"
            }
            return "folder"
        }
        return item.isImage ? "photo" : "note.text"
    }

    private var metadata: some View {
        HStack(spacing: 7) {
            Image(systemName: sourceSymbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(selected ? HistoryPalette.selection : KP.muted)
                .frame(width: 17, height: 17).accessibilityHidden(true)
            Text(verbatim: source).truncationMode(.tail)
                .font(.system(size: 13, weight: .semibold))
                .help(screenshot ? kind : "\(kind) · \(source)")
            Spacer(minLength: 0)
            if merging && canMerge {
                if let position {
                    Text(verbatim: String(position))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).frame(minWidth: 22, minHeight: 22)
                        .background(KP.accent, in: Capsule())
                        .fixedSize().accessibilityHidden(true)
                } else {
                    Circle().strokeBorder(KP.muted, lineWidth: 1.2)
                        .frame(width: 21, height: 21).accessibilityHidden(true)
                }
            } else {
                if selected && differentiate {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(KP.accent)
                        .accessibilityHidden(true)
                }
                ageLabel
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 13)
        .frame(height: 38)
    }

    private func age(at now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(item.date) / 60))
        if minutes == 0 { return "刚刚" }
        if minutes < 60 { return "\(minutes) 分钟前" }
        if minutes < 1440 { return "\(minutes / 60) 小时前" }
        return "\(minutes / 1440) 天前"
    }

    @ViewBuilder
    private var preview: some View {
        if item.isImage {
            HistoryThumbnail(item: item, store: store)
                .id(item)  // Never show an old thumbnail after an edit.
        } else if let text = store.textPreview(item.id) {
            let url = (text.hasPrefix("https://") || text.hasPrefix("http://"))
                && !text.contains(where: { $0.isWhitespace }) && URL(string: text)?.host != nil
            // Links have a distinct appearance, but a click still selects
            // the card. No automatic opening or network preview.
            Text(verbatim: text)
                .underline(url)
                .foregroundStyle(url ? KP.accent : HistoryPalette.text)
                .font(.system(size: item.isTemplate ? 14 : 15, weight: .regular))
                .lineSpacing(item.isTemplate ? 1 : 4)
                .lineLimit(selected ? 5 : 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 15).padding(.vertical, 3)
                .clipped()
        } else {
            Text("预览暂不可用").foregroundStyle(KP.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func cardAction(_ command: HistoryAction, _ symbol: String, _ title: String) -> some View {
        Button { action(command) } label: {
            Image(systemName: symbol)
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title).help(title)
    }

    private var hasTemplate: Bool {
        item.isTemplate || (item.isText && store.templateID(for: item.id) != nil)
    }

    private var favoriteLabel: String {
        if hasTemplate { return "重命名收藏" }
        return "收藏为模板"
    }

    private var singleLineTitle: String { canPasteText ? "去换行粘贴" : "去换行复制" }

    private static let toolbarHeight: CGFloat = 40
    private static let recognitionHeight: CGFloat = 34

    // The summary and the selected controls occupy the same space. Moving
    // through recognized images with the arrow keys keeps previews aligned.
    private func recognitionSummary(_ text: String) -> some View {
        Button {
            select()
            reading = item
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "text.viewfinder").accessibilityHidden(true)
                Text(verbatim: text.prefix(220).split(whereSeparator: \.isWhitespace).joined(separator: " "))
                    .lineLimit(2).lineSpacing(3).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up").font(.caption2).accessibilityHidden(true)
            }
            .font(.system(size: 13))
            .foregroundStyle(KP.muted)
            .padding(.horizontal, 13)
            .frame(height: Self.recognitionHeight + Self.toolbarHeight)
            .contentShape(Rectangle())
        }
        .help("展开识别文字")
    }

    private var recognitionActions: some View {
        HStack(spacing: 5) {
            Button { reading = showsText ? nil : item } label: {
                HStack(spacing: 4) {
                    Image(systemName: showsText ? "photo" : "text.viewfinder")
                    Text(showsText ? "查看原图" : "查看文字")
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 28).contentShape(Rectangle())
            }
            .accessibilityLabel(showsText ? "查看原图" : "展开识别文字")
            .help(showsText ? "查看原图" : "展开识别文字")
            if canPasteText {
                Button { useOCR(true) } label: {
                    Text("粘贴文字")
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background(KP.highlight, in: Capsule())
                        .contentShape(Capsule())
                }.help("粘贴图片中的文字")
            }
            Button { useOCR(false) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "doc.on.doc")
                    if !canPasteText { Text("复制文字") }
                }
                .frame(minWidth: 32, maxWidth: canPasteText ? 32 : .infinity, minHeight: 28)
                .background(KP.highlight, in: Capsule())
                .contentShape(Capsule())
            }
            .accessibilityLabel("复制文字").help("复制文字")
        }
        .lineLimit(1)
        .font(.system(size: 12.5, weight: .medium)).foregroundStyle(KP.accent)
        .padding(.horizontal, 12)
        .frame(height: Self.recognitionHeight, alignment: .bottom)
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            if item.isImage {
                cardAction(.edit, "pencil", "编辑")
                cardAction(.save, "square.and.arrow.down", "保存")
                cardAction(.pin, "pin", "置顶贴图")
                    .focusable()
                    .focused(pinFocused, equals: .pin)
            } else {
                cardAction(.copy, "doc.on.doc", "复制")
                if item.isFile {
                    cardAction(.reveal, "folder", "在访达中显示（⌘R）")
                } else {
                    cardAction(.preview, "eye", "预览")
                    Button(action: favorite) {
                        Image(systemName: item.isTemplate ? "pencil" : hasTemplate ? "star.fill" : "star")
                            .foregroundStyle(hasTemplate ? KP.accent : HistoryPalette.text)
                            .frame(maxWidth: .infinity, minHeight: 32).contentShape(Rectangle())
                    }.help(favoriteLabel).accessibilityLabel(favoriteLabel)
                }
            }
            Menu {
                menu
            } label: {
                Image(systemName: "ellipsis").font(.body.bold())
                    .frame(width: 30, height: 28).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(HistoryPalette.text)
            .fixedSize()
            .frame(maxWidth: .infinity)
            .accessibilityLabel("更多操作").help("更多操作")
        }
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(HistoryPalette.text)
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private var menu: some View {
        if !copiesOnly { Button("粘贴") { action(.paste) } }
        if item.isText { Button(singleLineTitle) { action(.pasteSingleLine) } }
        Button(copiesOnly ? "复制到剪贴板" : "仅复制") { action(.copy) }
        Button(HistoryAction.previewTitle(for: item, in: store)) { action(.preview) }
        if item.isFile {
            Button("在访达中显示") { action(.reveal) }
        }
        if item.isText {
            Button(favoriteLabel, action: favorite)
        }
        if item.isImage {
            Divider()
            if ocr != nil {
                if canPasteText { Button("粘贴图片中的文字") { useOCR(true) } }
                Button("复制文字") { useOCR(false) }
                Divider()
            }
            Button("编辑") { action(.edit) }
            Button("保存") { action(.save) }
            Button("置顶贴图") { action(.pin) }
        }
        Divider()
        Button(item.isTemplate ? "移除收藏" : item.isFile ? "删除历史记录" : "删除",
               role: .destructive) { action(.delete) }
    }
}

@MainActor
private struct HistoryFilePreview: View {
    let item: ClipRecord
    let store: HistoryStore
    let preview: () -> Void

    var body: some View {
        Group {
            if store.isCurrentAndAccessible(item), case .files(let urls) = store.content(item.id),
               let first = urls.first {
                if !item.isVideo || store.ownsRecording(item.id),
                   let recording = HistoryRecording(item: item, urls: urls, store: store) {
                    HistoryRecordingCard(recording: recording, store: store, preview: preview)
                        .id(item)
                } else if urls.count == 1 {
                    single(first)
                        .preference(key: HistoryCardDetail.self, value: fileType(first))
                } else {
                    multiple(urls)
                        .preference(key: HistoryCardDetail.self, value: item.isVideo ? "视频" : "文件")
                }
            } else {
                Text("预览暂不可用").foregroundStyle(KP.muted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 12)
        .clipped()
    }

    private func fileType(_ url: URL) -> String {
        if url.hasDirectoryPath { return "文件夹" }
        let ext = url.pathExtension.uppercased()
        if ext.isEmpty || ext.count > 10 { return "文件" }
        if item.isVideo { return ext + " 视频" }
        return ext + (ext == "PDF" ? " 文档" : " 文件")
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
                Text(item.isVideo ? "\(urls.count) 个视频" : "\(urls.count) 个项目")
                Spacer(minLength: 0)
                if urls.count > 3 { Text("另有 \(urls.count - 3) 项").fontWeight(.regular) }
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
    let item: ClipRecord
    let store: HistoryStore
    @HistoryState private var thumbnail: NSImage?
    @HistoryState private var failed = false

    var body: some View {
        Group {
            if let thumbnail {
                Image(nsImage: thumbnail).renderingMode(.original).resizable().interpolation(.high).scaledToFit()
            } else if failed {
                Text("预览暂不可用").foregroundStyle(KP.muted)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KP.background)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(KP.line, lineWidth: 0.7))
        .padding(.horizontal, 12)
        .accessibilityLabel("图片预览")
        .task(id: item) {
            let loaded = await store.loadThumbnail(item.id)
            guard !Task.isCancelled else { return }
            thumbnail = loaded
            failed = loaded == nil
        }
        .onDisappear {
            // Lazy stacks retain state for offscreen rows. Let the store's
            // bounded cache decide which thumbnails are kept in memory.
            thumbnail = nil
            failed = false
        }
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
private struct HistoryKeyEvents: NSViewRepresentable {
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

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            super.viewWillMove(toWindow: newWindow)
            guard newWindow != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, !window.ignoresMouseEvents, window.isKeyWindow,
                      event.window == nil || event.window === window,
                      window.attachedSheet == nil, NSApp.modalWindow == nil || NSApp.modalWindow === window
                else { return event }
                let field = window.firstResponder as? NSTextView
                guard field?.hasMarkedText() != true else { return event }
                return handler?(event, field != nil) == true ? nil : event
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

// The native scroll view handles trackpads. Map a conventional mouse wheel
// to the horizontal axis only when the pointer is over the cards.
private struct HistoryWheelEvents: NSViewRepresentable {
    func makeNSView(context: Context) -> Observer { Observer(frame: .zero) }
    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        private var monitor: Any?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            super.viewWillMove(toWindow: newWindow)
            guard newWindow != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window, !window.ignoresMouseEvents, event.window === window,
                      !event.hasPreciseScrollingDeltas,
                      event.scrollingDeltaX == 0, event.scrollingDeltaY != 0,
                      let scroll = enclosingScrollView, let document = scroll.documentView,
                      scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil))
                else { return event }
                // Keep a conventional wheel vertical over an expanded OCR result.
                if let nested = window.contentView?.hitTest(event.locationInWindow)?.enclosingScrollView,
                   nested !== scroll, nested.isDescendant(of: scroll) { return event }
                let clip = scroll.contentView
                let x = clip.bounds.minX - event.scrollingDeltaY * 38
                clip.scroll(to: NSPoint(x: max(0, min(document.bounds.width - clip.bounds.width, x)), y: clip.bounds.minY))
                scroll.reflectScrolledClipView(clip)
                return nil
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

    private var title: String {
        if draft.removing { return "移除收藏？" }
        return draft.item.isTemplate ? "重命名收藏" : "收藏为模板"
    }

    private var problem: String? {
        if failed { return draft.removing ? "未能移除，请重试" : "未能保存，请重试" }
        if draft.removing || name.isEmpty { return nil }
        return HistoryStore.validTemplateName(name) == nil ? "请输入 1 至 80 字的单行名称" : nil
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
                Text("移除后无法恢复。普通历史记录不受影响。")
                    .font(.callout).foregroundStyle(KP.muted).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: store.textPreview(draft.item.id) ?? "")
                    .font(.callout).lineLimit(2).foregroundStyle(KP.muted)
                TextField("模板名称", text: $name)
                    .font(.system(size: 14))
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10).frame(height: 34)
                    .background(KP.card, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(editing ? KP.accent : KP.line))
                    .focused($editing)
                    .onChange(of: name) { _, _ in failed = false }
                    .onSubmit(commit)
                    .accessibilityLabel("模板名称")
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(Color.red) }
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                Button("取消") { dismiss(nil) }
                    .frame(minWidth: 54, minHeight: 30).contentShape(Capsule())
                if draft.removing {
                    Button("移除", role: .destructive, action: commit)
                        .foregroundStyle(Color.red)
                        .frame(width: 64, height: 32).background(Color.red.opacity(0.12), in: Capsule())
                } else {
                    Button("保存", action: commit).buttonStyle(KPPrimaryButtonStyle())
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

