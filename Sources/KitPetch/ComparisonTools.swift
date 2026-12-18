import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ComparisonTools: View {
    @ObservedObject var pair: ComparisonWorkspace
    let canSlide: Bool
    @Binding var sideBySide: Bool
    let export: () -> Void

    private var linkHelp: String {
        if pair.alignment != nil {
            return pair.linked ? "已对齐相同内容，关闭联动可查看两张完整截图" : "对齐相同内容并同步缩放与移动"
        }
        return pair.linked ? "关闭联动并恢复两侧初始视图，保留标注" : "联动两侧的缩放与移动"
    }

    var body: some View {
        HStack(spacing: 10) {
            if canSlide {
                Picker("对照方式", selection: $sideBySide) {
                    Text("滑杆").tag(false)
                    Text("并排").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 112)
            } else {
                Label("并排对照", systemImage: "rectangle.split.2x1")
                    .help(pair.alignment != nil ? "对照两张截图的共同区域" : "未能可靠对齐，可以关闭联动后分别调整")
            }
            Button {
                pair.setLinked(!pair.linked)
            } label: {
                Label("联动", systemImage: pair.linked ? "link" : "link.badge.plus")
                    .foregroundStyle(pair.linked ? KP.accent : KP.muted)
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(KPGlass(radius: 16)).contentShape(Capsule())
            }
            .accessibilityAddTraits(pair.linked ? .isSelected : [])
            .accessibilityValue(pair.linked ? "已开启" : "已关闭")
            .help(linkHelp)
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                ForEach(ComparisonWorkspace.Tool.allCases, id: \.self) { tool in
                    let active = pair.tool == tool
                    Button { pair.choose(tool) } label: {
                        Image(systemName: tool.symbol)
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 30, height: 30)
                            .foregroundStyle(active ? Color.white : Color.primary)
                            .background(active ? KP.selection : Color.clear, in: Circle())
                            .contentShape(Circle())
                    }
                    .accessibilityLabel(tool.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .help(tool.help)
                }
                Divider().frame(height: 16).padding(.horizontal, 4)
                ComparisonInkButton(pair: pair)
                    .id(ObjectIdentifier(pair))
            }.padding(3).background(KPGlass(radius: 18))
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Button { pair.undo() } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 27, height: 30).contentShape(Rectangle())
                }.keyboardShortcut(pair.editingText ? nil : KeyboardShortcut("z", modifiers: .command))
                .disabled(!pair.canUndo).help("撤销\(pair.title(pair.active))截图的标注").accessibilityLabel("撤销")
                Button { pair.redo() } label: {
                    Image(systemName: "arrow.uturn.forward").frame(width: 27, height: 30).contentShape(Rectangle())
                }.keyboardShortcut(pair.editingText ? nil : KeyboardShortcut("z", modifiers: [.command, .shift]))
                .disabled(!pair.canRedo).help("重做\(pair.title(pair.active))截图的标注").accessibilityLabel("重做")
            }
            Button("导出并排图…", action: export)
                .buttonStyle(.borderedProminent).controlSize(.regular)
                .help("按原始像素导出两张完整截图及标注。敏感内容请用实色遮挡")
        }
        .lineLimit(1).buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 14)
    }
}

/// Native menu symbols all inherit the same tint. Use the editor's color
/// swatches directly so each preview matches the pixels drawn on the image.
@MainActor
private struct ComparisonInkButton: View {
    @ObservedObject var pair: ComparisonWorkspace
    @ViewState private var picking = false

    var body: some View {
        Button { picking.toggle() } label: {
            Circle()
                .fill(Color(nsColor: pair.ink.color))
                .overlay(Circle().strokeBorder(Color.gray.opacity(0.45)))
                .frame(width: 18, height: 18)
                .frame(width: 30, height: 30).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("标注颜色")
        .accessibilityValue(pair.ink.rawValue)
        .disabled(!pair.canChangeInk)
        .help(pair.canChangeInk ? "标注颜色 · " + pair.ink.rawValue : "马赛克和实色遮挡不支持改色")
        .popover(isPresented: $picking) {
            EditorPalette(selection: Binding(get: { pair.ink }, set: {
                pair.ink = $0
                picking = false
            })).padding(12)
        }
    }
}

@MainActor
struct ComparisonPairStage: View {
    @ObservedObject var pair: ComparisonWorkspace
    let historyDate: String
    let currentDate: String
    let density: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            pane(.history, date: historyDate)
            Divider()
            pane(.current, date: currentDate)
        }
    }

    private func pane(_ side: ComparisonWorkspace.Side, date: String) -> some View {
        GeometryReader { proxy in
            let size = CGSize(width: proxy.size.width, height: max(1, proxy.size.height - 40))
            let crop = pair.document(side).state.crop
            let title = pair.title(side)
            let dimensions = "\(Int(crop.width)) × \(Int(crop.height)) px"
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button { pair.activate(side) } label: {
                        Text(title).fontWeight(.semibold)
                            .foregroundStyle(pair.active == side && (!pair.linked || pair.canUndo || pair.canRedo)
                                             ? KP.accent : Color.primary)
                    }.buttonStyle(.plain).help("切换到\(title)截图")
                    ViewThatFits(in: .horizontal) {
                        if !date.isEmpty {
                            Text(verbatim: "\(date)   \(dimensions)")
                            Text(date)
                        }
                        Text(verbatim: dimensions)
                    }.foregroundStyle(KP.muted)
                    Spacer(minLength: 2)
                    ComparisonZoomControls(
                        zoom: Binding(get: { pair.camera(side).zoom }, set: {
                            pair.zoom(side, to: $0, size: size, density: density)
                        }),
                        fit: pair.fit(side, size: size, density: density),
                        sideTitle: title, shortcuts: pair.active == side && !pair.editingText,
                        maximum: pair.maximumZoom(side)
                    )
                }
                .font(.system(size: 12)).monospacedDigit().lineLimit(1)
                .frame(height: 40).padding(.horizontal, 14)
                ComparisonPane(pair: pair, side: side, density: density)
                    .accessibilityLabel("\(title)截图")
            }
        }
    }

}

struct ComparisonZoomControls: View {
    @Binding var zoom: CGFloat?
    let fit: CGFloat
    var sideTitle: String?
    var shortcuts = true
    var maximum: CGFloat = 8

    private static let levels: [CGFloat] = [0.05, 0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8]

    var body: some View {
        let level = zoom ?? fit
        let steps = Self.levels.filter { $0 < maximum - 0.001 } + [maximum]
        let edge: CGFloat = sideTitle == nil ? 28 : 25
        let title = (sideTitle ?? "") + "截图"
        HStack(spacing: 0) {
            Button { zoom = steps.last { $0 < level - 0.001 } } label: {
                Image(systemName: "minus").frame(width: edge, height: edge).contentShape(Circle())
            }
            .disabled(level <= 0.05).accessibilityLabel("缩小\(title)").help("缩小")
            .keyboardShortcut(shortcuts ? KeyboardShortcut("-") : nil)
            Menu {
                Button("适合窗口") { zoom = nil }.keyboardShortcut(shortcuts ? KeyboardShortcut("0") : nil)
                Button("实际像素") { zoom = 1 }.keyboardShortcut(shortcuts ? KeyboardShortcut("1") : nil)
                Divider()
                ForEach(steps, id: \.self) { amount in
                    Button("\(Int((amount * 100).rounded()))%") { zoom = amount }
                }
            } label: {
                Text(zoom == nil ? "适合窗口" : "\(Int((level * 100).rounded()))%").monospacedDigit()
            }
            .menuStyle(.borderlessButton).frame(width: sideTitle == nil ? 86 : 76)
            .accessibilityLabel("\(title)缩放比例").help("双指捏合缩放，双击切换实际像素与适合窗口")
            Button { zoom = steps.first { $0 > level + 0.001 } } label: {
                Image(systemName: "plus").frame(width: edge, height: edge).contentShape(Circle())
            }
            .disabled(level >= maximum - 0.001).accessibilityLabel("放大\(title)").help("放大")
            .keyboardShortcut(shortcuts ? KeyboardShortcut("=") : nil)
        }
        .buttonStyle(.plain).padding(2).background(KPGlass(radius: 16))
    }
}

extension ComparisonSession {
    func exportPair(_ pair: ComparisonWorkspace) {
        guard let window = hostWindow, workspace === pair else { return }
        pair.commitText()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.title = "导出并排图"
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        panel.nameFieldStringValue = "KitPetch 对照 " + format.string(from: Date()) + ".png"
        let reference = pair.title(.history) == "参考" ? "参考图" : "历史截图"
        panel.message = "按原始尺寸保存完整画面，左侧为\(reference)，右侧为当前截图。"
        panel.beginSheetModal(for: window) { [weak self, weak pair, weak window] response in
            guard response == .OK, let self, let pair, let window, self.workspace === pair,
                  let url = panel.url else { return }
            self.validateSelection()
            guard self.workspace === pair else { return }
            func fail(_ text: String) {
                let alert = NSAlert()
                alert.messageText = "无法导出并排图"
                alert.informativeText = text
                alert.beginSheetModal(for: window)
            }
            guard let image = pair.flattened(), let data = StillFormat.pngData(image, dpi: nil) else {
                fail("合成后的图片过大或内存不足。原截图和标注均已保留。")
                return
            }
            do { try StillExport(format: .png, maximumBytes: .max).writeCopy(data, to: url) }
            catch StillExportError.wouldOverwrite { fail("已存在同名文件。请更换名称以保存新副本。") }
            catch { fail(error.localizedDescription) }
        }
    }
}
