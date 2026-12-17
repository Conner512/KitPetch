import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct WindowCaptureSettings: View {
    @ObservedObject var controller: AppController
    private var style: WindowCaptureStyle { controller.prefs.windowCaptureStyle }

    var body: some View {
        SettingsGroup("窗口截图") {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("背景").fontWeight(.medium)
                    Text(note).font(SettingsStyle.note).foregroundStyle(KP.muted)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                HStack(spacing: 12) {
                    ForEach(WindowCaptureStyle.Mode.allCases, id: \.self) { mode in
                        choice(mode)
                    }
                }
            }.padding(.vertical, 14)
            if style.mode == .gradient {
                KPDivider()
                HStack {
                    Text("渐变样式").fontWeight(.medium)
                    Spacer()
                    Picker("渐变样式", selection: $controller.prefs.windowCaptureStyle.gradient) {
                        ForEach(ShotBackground.gradientNames.indices, id: \.self) { index in
                            Text(ShotBackground.gradientNames[index]).tag(index)
                        }
                    }.settingsPicker(width: 166)
                }.frame(minHeight: SettingsStyle.rowHeight)
            } else if style.mode == .custom {
                KPDivider()
                HStack(spacing: 12) {
                    Text("背景图片").fontWeight(.medium).fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: style.imagePath.map { ($0 as NSString).lastPathComponent } ?? "未选择")
                        .foregroundStyle(KP.muted).font(SettingsStyle.note)
                        .lineLimit(1).truncationMode(.middle)
                    Button("更改…") { choose(.custom) }.fixedSize()
                }.frame(minHeight: SettingsStyle.rowHeight)
            }
            if style.mode != .transparent {
                KPDivider()
                slider("留白", $controller.prefs.windowCaptureStyle.padding, range: WindowCaptureStyle.paddingRange)
                KPDivider()
                slider("阴影", $controller.prefs.windowCaptureStyle.shadow, range: WindowCaptureStyle.shadowRange)
            }
        }
    }

    private var note: String {
        switch style.mode {
        case .transparent: "保留窗口原始尺寸和透明边角。"
        case .wallpaper: "跟随截图所在屏幕的当前壁纸。\n按住 ⇧ 点击窗口可临时去掉背景。"
        case .custom: "按住 ⇧ 点击窗口可临时去掉背景。\n图片不可用时改用内置渐变。"
        case .gradient: "按住 ⇧ 点击窗口可临时去掉背景。"
        }
    }

    private func choice(_ mode: WindowCaptureStyle.Mode) -> some View {
        let selected = mode == style.mode
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button { choose(mode) } label: {
            VStack(spacing: 7) {
                WindowCaptureSample(mode: mode, gradient: style.gradient)
                    .frame(width: 66, height: 46)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(KP.line.opacity(0.6), lineWidth: 0.6))
                    .overlay(shape.inset(by: -3).stroke(selected ? KP.accent : .clear, lineWidth: 2))
                Text(mode.title)
                    .font(SettingsStyle.note).fontWeight(selected ? .semibold : .regular)
                    .foregroundStyle(selected ? KP.accent : KP.muted)
            }
            .frame(width: 70)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func choose(_ mode: WindowCaptureStyle.Mode) {
        var next = style
        if mode == .custom {
            let picker = NSOpenPanel()
            picker.title = "选择窗口背景图片"
            picker.allowedContentTypes = [.image]
            picker.allowsMultipleSelection = false
            picker.canChooseDirectories = false
            guard controller.runModal({ picker.runModal() }) == .OK, let url = picker.url else { return }
            guard ShotBackground.cachedImage(url) != nil else {
                controller.inform("无法读取这张图片", "请选取已下载到本机的图片文件。")
                return
            }
            next.imagePath = url.path
        } else {
            next.imagePath = nil
        }
        next.mode = mode
        controller.prefs.windowCaptureStyle = next
    }

    private func slider(_ title: String, _ value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        let amount = Binding<Double>(get: { Double(value.wrappedValue) }, set: { n in
            let result = Int(n.rounded())
            if result != value.wrappedValue { value.wrappedValue = result }
        })
        let label = "\(value.wrappedValue) pt"
        return HStack(spacing: 12) {
            Text(title).fontWeight(.medium)
            Spacer(minLength: 0)
            // Round in the binding so macOS doesn't draw up to 181 tick marks.
            Slider(value: amount, in: Double(range.lowerBound)...Double(range.upperBound))
                .frame(width: 214)
                .accessibilityLabel(title).accessibilityValue(label)
            Text(label).monospacedDigit().foregroundStyle(KP.muted)
                .frame(width: 56, alignment: .trailing)
        }.frame(minHeight: SettingsStyle.rowHeight)
    }
}

/// Keep the preference tiles illustrative. Opening Settings should not read
/// a user's wallpaper, their selected file or any on-screen pixels.
private struct WindowCaptureSample: View {
    let mode: WindowCaptureStyle.Mode
    let gradient: Int

    var body: some View {
        ZStack {
            switch mode {
            case .wallpaper:
                LinearGradient(colors: [Color(red: 0.34, green: 0.58, blue: 0.95),
                                        Color(red: 1, green: 0.77, blue: 0.47),
                                        Color(red: 1, green: 0.48, blue: 0.30)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(.white.opacity(0.65)).frame(width: 9).offset(x: 23, y: -12)
                Path { path in
                    path.move(to: CGPoint(x: 0, y: 21))
                    path.addLine(to: CGPoint(x: 41, y: 43))
                    path.addLine(to: CGPoint(x: 66, y: 26))
                    path.addLine(to: CGPoint(x: 66, y: 46))
                    path.addLine(to: CGPoint(x: 0, y: 46))
                    path.closeSubpath()
                }.fill(Color(red: 0.18, green: 0.30, blue: 0.52))
            case .gradient:
                if let image = ShotBackground(style: .gradient(gradient)).thumbnail(side: 96) {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                }
            case .custom:
                KP.canvas
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 21, weight: .medium)).foregroundStyle(KP.muted)
            case .transparent:
                Canvas { context, _ in
                    context.fill(Path(CGRect(x: 0, y: 0, width: 66, height: 46)), with: .color(.white))
                    for row in 0..<8 {
                        for column in 0..<11 where (column + row).isMultiple(of: 2) {
                            let tile = CGRect(x: column * 6, y: row * 6, width: 6, height: 6)
                            context.fill(Path(tile), with: .color(.black.opacity(0.13)))
                        }
                    }
                }
            }
            if mode != .custom {
                RoundedRectangle(cornerRadius: 4).fill(.white).frame(width: 38, height: 26)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 1.5) {
                            ForEach([Color.red, .orange, .green], id: \.self) { color in
                                Circle().fill(color).frame(width: 3, height: 3)
                            }
                        }.padding(3)
                    }
            }
        }.accessibilityHidden(true)
    }
}
