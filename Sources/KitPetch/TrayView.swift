import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The surrounding top panel owns the glass surface and drop destination.
@MainActor
struct TrayView: View {
    @ObservedObject var store: TrayStore
    let onCopyNames: (String) -> Void
    var dropping = false
    var interactive = true
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var hovered: URL?

    var body: some View {
        Group {
            if store.files.isEmpty {
                empty
            } else {
                VStack(spacing: 9) {
                    shelf
                    if let notice = store.notice {
                        Text(notice).font(.system(size: 12)).foregroundStyle(.orange).lineLimit(1)
                    }
                    footer
                }
            }
        }
        .animation(reduced ? nil : .easeOut(duration: 0.18), value: store.files.isEmpty)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .environment(\.colorScheme, .dark)
        .environment(\.controlActiveState, .key)
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityHidden(true)
            Text(dropping ? "松开即可暂存" : "将文件拖到这里").font(.system(size: 14, weight: .semibold))
            Text("暂存后可拖出文件，或复制文件名")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(dropping ? Color.cyan.opacity(0.11) : Color.white.opacity(0.055),
                    in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20)
            .strokeBorder(dropping ? Color.cyan.opacity(0.65) : Color.white.opacity(0.27),
                          style: StrokeStyle(lineWidth: 1, dash: dropping ? [] : [5, 4])))
    }

    private var shelf: some View {
        GeometryReader { geometry in
            let columns = max(2, Int((geometry.size.width + 8) / 86))
            let peek: CGFloat = store.files.count > columns ? 16 : 0
            let width = floor((geometry.size.width + 8 - peek) / CGFloat(columns)) - 8
            // Avoid a scroll view and its gesture recognizer when all
            // files fit. A short row stays left aligned as files arrive.
            if store.files.count <= columns {
                HStack(spacing: 8) {
                    ForEach(store.files, id: \.self) { url in
                        tile(url, width: width, height: geometry.size.height)
                    }
                }
            } else {
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: store.files.count > columns) {
                        LazyHStack(spacing: 8) {
                            ForEach(store.files, id: \.self) { url in
                                tile(url, width: width, height: geometry.size.height).id(url)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .onAppear {
                        if let last = store.files.last, store.selection.contains(last) {
                            reader.scrollTo(last, anchor: .trailing)
                        }
                    }
                    .onChange(of: store.files) { previous, current in
                        guard current.count > previous.count, let last = current.last else { return }
                        reader.scrollTo(last, anchor: .trailing)
                    }
                }
            }
        }
    }

    private func tile(_ url: URL, width: CGFloat, height: CGFloat) -> some View {
        let selected = store.selection.contains(url)
        let radius = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let size = min(31, width * 0.38, max(18, height - 64))
        let name = FileReferences.name(url)
        let ext = url.hasDirectoryPath ? "" : url.pathExtension
        let kind = url.hasDirectoryPath ? "文件夹" : ext.isEmpty ? "文件" : ext.uppercased()
        let icon = fileIcon(url)
        return VStack(spacing: 5) {
            Image(systemName: icon.symbol)
                .font(.system(size: size, weight: .medium)).foregroundStyle(icon.tint.gradient)
                .frame(height: size + 4)
            VStack(spacing: 1) {
                Text(verbatim: ext.isEmpty ? name : url.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 12, weight: .medium))
                Text(verbatim: kind).font(.system(size: 10, weight: .medium))
                    .tracking(0.4).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.middle).padding(.horizontal, 5)
        }
        .frame(width: width, height: max(1, height))
        .background(.white.opacity(selected ? 0.15 : hovered == url ? 0.10 : 0.055), in: radius)
        .overlay(radius.strokeBorder(.white.opacity(selected ? 0.54 : 0.08), lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .symbolRenderingMode(.palette).foregroundStyle(.black, .white)
                    .font(.system(size: 14, weight: .medium)).padding(5)
            }
        }
        .overlay {
            if interactive { TrayDragSurface(store: store, file: url) }
        }
        .onHover { inside in
            if inside { hovered = url } else if hovered == url { hovered = nil }
        }
        .help(name + "\n按住 ⌘ 点选多项，⇧ 连选")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { store.select(url, modifiers: .command) }
    }

    private func fileIcon(_ file: URL) -> (symbol: String, tint: Color) {
        if file.hasDirectoryPath { return ("folder.fill", .cyan) }
        let ext = file.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext) ?? .data
        if type.conforms(to: .pdf) || ext == "pdf" { return ("doc.text.fill", .red) }
        if type.conforms(to: .spreadsheet) || ["xls", "xlsx", "csv"].contains(ext) { return ("tablecells.fill", .green) }
        if type.conforms(to: .presentation) || ["ppt", "pptx"].contains(ext) { return ("rectangle.on.rectangle.fill", .orange) }
        if type.conforms(to: .image) || ["png", "jpg", "jpeg", "gif", "heic", "webp"].contains(ext) {
            return ("photo.fill", .cyan)
        }
        if type.conforms(to: .movie) || FileReferences.isVideo([file]) { return ("film.fill", .purple) }
        if type.conforms(to: .audio) { return ("music.note", .pink) }
        if type.conforms(to: .archive) { return ("archivebox.fill", .yellow) }
        return ("doc.text.fill", .white)
    }

    private var footer: some View {
        HStack(spacing: 7) {
            Button { store.toggleAll() } label: {
                Image(systemName: store.allSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 28, height: 30).contentShape(Rectangle())
            }
            .help(store.allSelected ? "取消全选" : "全选")
            .accessibilityLabel(store.allSelected ? "取消全选" : "全选")
            ViewThatFits(in: .horizontal) {
                Text("\(store.selection.count) / \(store.files.count)").fixedSize()
                Text("\(store.selection.count)")
            }
            .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
            .accessibilityLabel("已选 \(store.selection.count) 项，共 \(store.files.count) 项")
            Spacer(minLength: 0)
            Button { store.removeSelected() } label: {
                Text("移除").frame(width: 52, height: 30)
                    .background(.white.opacity(0.11), in: Capsule()).contentShape(Capsule())
            }
            .help("从托盘移除选中项，保留原文件")
            .disabled(store.selection.isEmpty)
            Button { onCopyNames(store.nameList) } label: {
                Label("复制文件名", systemImage: "doc.on.doc")
                    .foregroundStyle(.black).frame(width: 106, height: 30)
                    .background(.white, in: Capsule()).contentShape(Capsule())
            }
            .help("复制选中的文件名，每行一个，包含扩展名")
            .disabled(store.selection.isEmpty)
        }
        .buttonStyle(.plain).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
        .opacity(store.selection.isEmpty ? 0.78 : 1)
    }
}

/// Use AppKit's source operation mask so a Finder drop cannot request a move.
struct TrayDragSurface: NSViewRepresentable {
    let store: TrayStore
    let file: URL

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.store = store
        view.file = file
    }

    final class Surface: NSView {
        weak var store: TrayStore?
        var file: URL?
        private var origin: NSPoint?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            origin = event.locationInWindow
        }

        override func mouseUp(with event: NSEvent) {
            defer { origin = nil }
            guard origin != nil, let file, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            store?.select(file, modifiers: event.modifierFlags)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let file, let store, let origin else { return }
            let p = event.locationInWindow
            guard hypot(p.x - origin.x, p.y - origin.y) >= 4 else { return }
            self.origin = nil
            let items = store.dragItems(startingAt: file, point: convert(p, from: nil))
            guard !items.isEmpty else { return }
            let session = beginDraggingSession(with: items, event: event, source: store)
            session.draggingFormation = .stack
            session.animatesToStartingPositionsOnCancelOrFail = true
        }
    }
}
