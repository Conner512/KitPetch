import AppKit
import SwiftUI

struct RecentPreviewPicker: View {
    @ObservedObject var browser: RecentPreviewBrowser
    let store: HistoryStore
    let choose: (RecentPreviews.Choice) -> Void

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let columns = RecentPreviewLayout.columns(width: width, largestGroup: browser.groups.map { $0.items.count }.max() ?? 0,
                                                      total: browser.options.count)
            let height = RecentPreviewLayout.tileHeight(width: width, columns: columns)
            VStack(spacing: 0) {
                header(width: width).frame(height: RecentPreviewLayout.header)
                if browser.visible.isEmpty {
                    Label(browser.options.isEmpty ? "暂无可恢复的预览" : "这段时间没有可恢复的预览",
                          systemImage: "photo.on.rectangle")
                        .font(.system(size: 14)).foregroundStyle(KP.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: RecentPreviewLayout.spacing) {
                            ForEach(browser.groups) { group in
                                VStack(alignment: .leading, spacing: 0) {
                                    if let title = group.title {
                                        HStack(spacing: 9) {
                                            Text(title).font(.system(size: 15, weight: .semibold))
                                            Text("\(group.items.count) 项").font(.system(size: 12))
                                                .foregroundStyle(KP.muted)
                                            Rectangle().fill(KP.line).frame(height: 1)
                                        }
                                        .frame(height: RecentPreviewLayout.dayHeader, alignment: .top)
                                    }
                                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: RecentPreviewLayout.spacing),
                                                             count: columns), spacing: RecentPreviewLayout.spacing) {
                                        ForEach(group.items) { item in
                                            tile(item).frame(height: height)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, RecentPreviewLayout.inset)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(browser.scope)
                }
                footer(width: width).frame(height: RecentPreviewLayout.footer)
            }
        }
        .background(KPGlass(radius: 24))
        .buttonStyle(.plain)
    }

    private func header(width: CGFloat) -> some View {
        HStack(spacing: 12) {
            if width >= 440 {
                Text("恢复预览").font(.system(size: 18, weight: .semibold))
                    .frame(width: width >= 850 ? 136 : nil, alignment: .leading)
            }
            Spacer(minLength: 0)
            if width >= 850 {
                HStack(spacing: 3) {
                    ForEach(RecentPreviewScope.allCases, id: \.self) { scope in
                        let active = browser.scope == scope
                        Button { browser.setScope(scope) } label: {
                            Text(scope.rawValue).font(.system(size: 13, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? KP.accent : .primary)
                                .frame(width: scope.days == nil ? 85 : 69, height: 29)
                                .background {
                                    if active {
                                        Capsule().fill(KP.card).shadow(color: .black.opacity(0.08), radius: 2, y: 1)
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
                .padding(3).background(KP.color(0xE7EBF1, 0x353C48), in: Capsule())
            } else {
                Menu {
                    ForEach(RecentPreviewScope.allCases, id: \.self) { scope in
                        Button { browser.setScope(scope) } label: {
                            if browser.scope == scope { Label(scope.rawValue, systemImage: "checkmark") }
                            else { Text(scope.rawValue) }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(browser.scope.rawValue)
                        Image(systemName: "chevron.down").font(.caption)
                    }
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(KP.accent)
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(KP.highlight, in: Capsule())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            Spacer(minLength: 0)
            Button { browser.toggleSelectionMode() } label: {
                HStack(spacing: 6) {
                    Image(systemName: browser.selecting ? "checkmark.circle.fill" : "checkmark.circle")
                    Text(browser.selecting ? "取消多选" : "多选")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(browser.selecting ? KP.accent : .primary)
                .frame(width: 94, height: 32)
                .background(browser.selecting ? KP.highlight : KP.muted.opacity(0.09), in: Capsule())
                .contentShape(Capsule())
            }
            .disabled(browser.options.isEmpty)
            Button { choose(.cancel) } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30).background(KP.muted.opacity(0.09), in: Circle())
                    .contentShape(Circle())
            }.accessibilityLabel("关闭").help("关闭（Esc）")
        }
        .lineLimit(1).padding(.horizontal, RecentPreviewLayout.inset)
    }

    private func tile(_ item: RecentPreviews.Item) -> some View {
        let selected = browser.selection.contains(item.id)
        let full = browser.selection.count >= RecentPreviewBrowser.limit && !selected
        return RecentPreviewTile(
            item: item, store: store, time: browser.timestamp(item),
            selecting: browser.selecting, selected: selected, full: full
        ) {
            if let choice = browser.activate(item, extending: NSEvent.modifierFlags.contains(.command)) {
                choose(choice)
            }
        }
    }

    @ViewBuilder private func footer(width: CGFloat) -> some View {
        HStack(spacing: 12) {
            if browser.selecting {
                Text("已选 \(browser.selection.count) / \(RecentPreviewBrowser.limit) 项")
                    .font(.system(size: 14, weight: .medium)).monospacedDigit()
                if width >= 690 {
                    HStack(spacing: 6) {
                        ForEach(browser.options.filter { browser.selection.contains($0.id) }) { item in
                            Button { browser.remove(item) } label: {
                                RecentPreviewThumbnail(item: item, store: store)
                                    .frame(width: 46, height: 30).clipShape(RoundedRectangle(cornerRadius: 5))
                                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(KP.line, lineWidth: 1))
                                    .contentShape(Rectangle())
                            }.help("取消选择 · \(browser.timestamp(item))")
                                .accessibilityLabel("取消选择 \(browser.timestamp(item))")
                        }
                    }
                }
                Button("清空选择") { browser.clear() }
                    .foregroundStyle(KP.accent).disabled(browser.selection.isEmpty)
                    .opacity(browser.selection.isEmpty ? 0 : 1)
                Spacer(minLength: 0)
                Button {
                    if let choice = browser.confirmation { choose(choice) }
                } label: {
                    HStack(spacing: 9) {
                        Text("恢复所选")
                        Image(systemName: "return").font(.system(size: 12, weight: .semibold))
                    }
                }
                .buttonStyle(KPPrimaryButtonStyle())
                .disabled(browser.confirmation == nil)
            } else if !browser.visible.isEmpty {
                Text("共 \(browser.visible.count) 项").foregroundStyle(KP.muted)
                Spacer(minLength: 0)
                if width >= 620 {
                    Text("按 1–5 恢复最近几项").foregroundStyle(KP.muted)
                }
                let count = min(browser.visible.count, RecentPreviewBrowser.limit)
                Button {
                    if let choice = browser.resolve(.first(count)) { choose(choice) }
                } label: {
                    Text(count == 1 ? "恢复预览" : "恢复最近 \(count) 项")
                }
                .buttonStyle(KPPrimaryButtonStyle())
            }
        }
        .font(.system(size: 13)).lineLimit(1).padding(.horizontal, RecentPreviewLayout.inset)
    }
}

private struct RecentPreviewTile: View {
    let item: RecentPreviews.Item
    let store: HistoryStore
    let time: String
    let selecting: Bool
    let selected: Bool
    let full: Bool
    let select: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        let kind = item.format?.title ?? "截图"
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        Button(action: select) {
            VStack(spacing: 0) {
                RecentPreviewThumbnail(item: item, store: store)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(selected || (hovered && !full) ? KP.accent : KP.line,
                                                lineWidth: selected ? 2.5 : hovered && !full ? 1.5 : 0.8))
                    .overlay(alignment: .topTrailing) {
                        if selecting {
                            ZStack {
                                Circle().fill(selected ? KP.selection : KP.color(0xFFFFFF, 0x263140).opacity(0.88))
                                Circle().strokeBorder(selected ? .white : KP.muted.opacity(0.7), lineWidth: 1.5)
                                if selected {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .frame(width: 23, height: 23).shadow(color: .black.opacity(0.12), radius: 2)
                            .padding(9).accessibilityHidden(true)
                        }
                    }
                HStack(spacing: 6) {
                    Image(systemName: item.format == nil ? "photo" : "film")
                    Text(kind).fontWeight(.medium)
                    Spacer(minLength: 3)
                    Text(time).foregroundStyle(KP.muted).monospacedDigit()
                }
                .font(.system(size: 13)).foregroundStyle(selected ? KP.accent : .primary).lineLimit(1)
                .padding(.horizontal, 4).frame(height: 30)
            }
            .contentShape(Rectangle())
        }
        .disabled(full)
        .onHover { hovered = $0 }
        .help(full ? "一次最多恢复 5 项" : selecting ? (selected ? "取消选择" : "选择") : "点击恢复，⌘ 点击多选")
        .accessibilityLabel("\(selecting ? "选择" : "恢复") \(kind)，\(time)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct RecentPreviewThumbnail: View {
    let item: RecentPreviews.Item
    let store: HistoryStore
    @ViewState private var thumbnail: NSImage?

    var body: some View {
        Rectangle().fill(KP.canvas)
            .overlay {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().interpolation(.high).scaledToFit()
                } else {
                    Image(systemName: item.format == nil ? "photo" : "film")
                        .font(.title2).foregroundStyle(KP.muted)
                }
            }
            .task(id: item.id) {
                let image = await item.thumbnail(in: store)
                if !Task.isCancelled { thumbnail = image }
            }
            .onDisappear { thumbnail = nil }
    }
}
