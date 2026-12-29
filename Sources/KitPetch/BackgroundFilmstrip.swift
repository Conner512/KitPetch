import SwiftUI

/// The foreground is shared by all 15 samples. It is rendered *through* the
/// editor, never from the original bitmap, and kept only while this strip is in
/// the view hierarchy. In particular, no disk, pasteboard, or history cache.
struct BackgroundFilmFrame: Equatable {
    let state: EditorDocument.State
    let original: CGImage?
    let scale: CGFloat

    init(_ document: EditorDocument) {
        var state = document.state
        // Only the backdrop paint varies between film frames. Reuse the
        // active margins, crop, corner clipping, shadow, lenses and masks.
        state.background.useSource(from: ShotBackground(style: .transparent))
        self.state = state
        original = document.original
        scale = document.scale
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.original === rhs.original && lhs.scale == rhs.scale && lhs.state == rhs.state
    }

    func render(_ document: EditorDocument) -> CGImage? {
        let plan = state.background.layout(content: state.crop.size, scale: scale)
        guard plan.isValid, let original, self == Self(document) else { return nil }
        let ratio = min(1, 240 / plan.size.width, 160 / plan.size.height)
        let size = CGSize(width: max(1, (plan.size.width * ratio).rounded()),
                          height: max(1, (plan.size.height * ratio).rounded()))
        guard let target = ShotBackground.bitmap(size, space: original.colorSpace) else { return nil }
        target.interpolationQuality = .none
        target.scaleBy(x: size.width / plan.size.width, y: size.height / plan.size.height)
        document.draw(in: target, state: state)
        return target.makeImage()
    }
}

struct BackgroundFilmstrip: View {
    struct Sample {
        let name: String
        let style: ShotBackground.Style
        let artwork: CGImage?
    }

    let samples: [Sample]
    let document: EditorDocument
    let compact: Bool
    let selected: ShotBackground.Style
    let choose: (ShotBackground.Style) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @SwiftUI.State private var snapshot: (key: BackgroundFilmFrame, image: CGImage)?
    @SwiftUI.State private var firstVisible: Int?

    private var size: CGSize { compact ? CGSize(width: 66, height: 38) : CGSize(width: 94, height: 56) }
    private var gap: CGFloat { compact ? 8 : 10 }
    private var selection: Int? { samples.firstIndex { $0.style == selected } }

    var body: some View {
        let key = BackgroundFilmFrame(document)
        // A newly edited mask or crop must hide the old pixels immediately,
        // including during task cancellation and undo. Do not cross-fade.
        let foreground = snapshot?.key == key ? snapshot?.image : nil
        GeometryReader { frame in
            let count = max(1, Int((frame.size.width - 68) / (size.width + gap)))
            HStack(spacing: 4) {
                arrow(-count)
                ScrollView(.horizontal) {
                    HStack(spacing: gap) {
                        ForEach(samples.indices, id: \.self) { i in
                            cell(samples[i], foreground: foreground).id(i)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.vertical, 4)
                }
                .contentMargins(.horizontal, 4, for: .scrollContent)
                .scrollIndicators(.hidden)
                .scrollPosition(id: $firstVisible, anchor: .leading)
                .onChange(of: selection, initial: true) { _, index in
                    guard let index else { return }
                    let start = firstVisible ?? 0
                    if !(start..<(start + count)).contains(index) {
                        firstVisible = max(0, index - count / 2)
                    }
                }
                .frame(height: size.height + (compact ? 8 : 28))
                arrow(count)
            }
            .frame(height: frame.size.height)
        }
        .task(id: key) { @MainActor in
            guard snapshot?.key != key, !Task.isCancelled else { return }
            snapshot = nil
            if let image = key.render(document), !Task.isCancelled { snapshot = (key, image) }
        }
    }

    private func arrow(_ step: Int) -> some View {
        let label = BackgroundText(locale)(step < 0 ? "上一组背景" : "下一组背景")
        return Button {
            // Set the native scroll target immediately. An animated position
            // can update the arrows before hit testing reaches the new page.
            firstVisible = min(max(0, samples.count - abs(step)), max(0, (firstVisible ?? 0) + step))
        } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Color.primary.opacity(0.06), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(step < 0 ? (firstVisible ?? 0) == 0 : (firstVisible ?? 0) + step >= samples.count)
        .accessibilityLabel(label).help(label)
    }

    private func cell(_ sample: Sample, foreground: CGImage?) -> some View {
        let chosen = sample.style == selected
        let shape = RoundedRectangle(cornerRadius: compact ? 7 : 10, style: .continuous)
        return Button { choose(sample.style) } label: {
            VStack(spacing: 5) {
                ZStack {
                    if let art = sample.artwork {
                        Image(decorative: art, scale: 2).resizable()
                    }
                    if let foreground {
                        Image(decorative: foreground, scale: 2).resizable().scaledToFit()
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.13), lineWidth: 0.8))
                .overlay {
                    // Animate only the selection ring. Never blend a previous
                    // thumbnail back into the rendered document.
                    shape.inset(by: -2).stroke(KP.accent, lineWidth: 2)
                        .opacity(chosen ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: chosen)
                }
                .overlay(alignment: .topTrailing) {
                    if chosen {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white).frame(width: 15, height: 15)
                            .background(KP.selection, in: Circle()).padding(3)
                    }
                }
                if !compact {
                    Text(sample.name).font(.system(size: 11, weight: chosen ? .semibold : .regular))
                        .foregroundStyle(chosen ? KP.accent : Color.primary)
                        .lineLimit(1).frame(width: size.width, height: 15)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(sample.name).accessibilityLabel(sample.name)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

struct BackgroundText {
    private let language: String
    init(_ locale: Locale) { language = locale.identifier }
    func callAsFunction(_ key: String) -> String {
        RecordingStrings.text(key, table: "Background", language: language)
    }
}
