import AppKit
import SwiftUI

enum PreviewAction {
    case edit, save, pin, copy, compare

    func availableForRecording(_ phase: RecordingInfo.Phase) -> Bool {
        switch self {
        case .edit, .copy: return phase == .ready
        case .save: return phase == .ready || phase == .originalOnly
        case .pin, .compare: return false
        }
    }
}

/// Copying and writing to history can succeed independently.
struct CaptureOutcome {
    let copyStatus: ShotCopyStatus?
    var copyFailed = false
    var saved = false

    var needsOutput: Bool { copyStatus == nil && !saved }
    var title: String {
        if let copyStatus { return copyStatus.rawValue }
        if copyFailed { return saved ? "复制失败 · 已保存" : "复制失败" }
        return saved ? "截图完成 · 已保存" : "截图完成"
    }

    func shouldTimeOut(seconds: Int, interacting: Bool) -> Bool {
        seconds > 0 && !needsOutput && !interacting
    }
}

// The option is visible even on a protected screenshot. Never dispatch a
// comparison for such a preview, including from an already open context menu.
private enum PreviewComparison {
    case hidden, available, excluded
    static let restrictedTitle = "截图对照（来源已排除）"

    static func entry(enabled: Bool, excluded: Bool, recording: Bool) -> Self {
        guard enabled, !recording else { return .hidden }
        return excluded ? .excluded : .available
    }
}

private final class CaptureCardState: ObservableObject {
    @Published var hovered = false
    @Published var comparison = PreviewComparison.hidden
    @Published var recording: RecordingInfo?
    @Published var poster: NSImage?
    @Published var playback: RecordingPlayback?
    @Published var showCodes: (() -> Void)?
    var togglePlayback: (() -> Void)?
    @Published var editing = false
    @Published var outcome: CaptureOutcome
    @Published var stackCount = 0
    @Published var sheetInset: CGFloat?

    init(outcome: CaptureOutcome) {
        self.outcome = outcome
    }
}

@MainActor
final class ImagePanels {
    private final class Preview {
        var display: CGDirectDisplayID
        let reference: ShotReference
        let record: ClipRecord?
        let state: CaptureCardState
        let thumbnail: NSImage
        let drag: () -> PreviewAttachment?
        let action: (PreviewAction) -> Bool
        var recording: RecordingDraft?
        var panel: FloatingImagePanel?
        var restoreEditor: ((ClipRecord?) -> Void)?
        var timer: Task<Void, Never>?
        var qrTask: Task<Void, Never>?
        var showingCodes = false
        var dragSource: PreviewDragSource?
        var dragging: Bool { dragSource != nil }
        var acting = false
        var showingMenu = false
        var waitingToDismiss = false
        var depth = 0
        var deadline: TimeInterval?
        var remaining: TimeInterval?

        init(display: CGDirectDisplayID, reference: ShotReference, record: ClipRecord?,
             state: CaptureCardState, thumbnail: NSImage, drag: @escaping () -> PreviewAttachment?,
             action: @escaping (PreviewAction) -> Bool) {
            self.display = display
            self.reference = reference
            self.record = record
            self.state = state
            self.thumbnail = thumbnail
            self.drag = drag
            self.action = action
        }
    }

    var previewOnLeft = false {
        didSet { if previewOnLeft != oldValue { arrange() } }
    }
    private let availableScreens: () -> [NSScreen]
    private let detect: (CGImage) async -> [ShotQRCode]
    init(availableScreens: @escaping () -> [NSScreen] = { NSScreen.screens },
         detect: @escaping (CGImage) async -> [ShotQRCode] = QRScanner.detect) {
        self.detect = detect
        self.availableScreens = availableScreens
    }

    private var previews: [Preview] = []
    // A closed, unbacked recording may be the only copy. Keep its existing
    // private lease until shutdown without publishing it to history or Recents.
    private var unsavedOriginals: [RecordingScratch] = []

    func keepOriginalForSession(_ source: RecordingScratch) {
        unsavedOriginals.append(source)
    }

    let recent = RecentPreviews()
    private let qrPreview = QRPreviewController()

    struct QRSource {
        let image: () -> CGImage?
        let copy: (String) -> Bool
    }

    // Bind to the exact preview instance. A committed edit may reuse both
    // session and record identifiers while replacing every source pixel.
    private func scan(_ image: CGImage, item: Preview, source: QRSource) {
        let detect = self.detect
        item.qrTask = Task(priority: .utility) { [weak self, weak item] in
            let codes = await detect(image)
            guard !Task.isCancelled, !codes.isEmpty, let self, let item else { return }
            item.state.showCodes = { [weak self, weak item] in
                guard let self, let item, !capturing, !item.acting, !item.dragging,
                      !item.state.editing, item.depth == 0, previews.contains(where: { $0 === item }),
                      let pixels = source.image() else { return }
                qrPreview.close()
                item.showingCodes = true
                pauseTimer(item)
                qrPreview.show(image: pixels, codes: codes, copy: source.copy) { [weak self, weak item] in
                    guard let self, let item else { return }
                    item.showingCodes = false
                    if previews.contains(where: { $0 === item }) { schedule(item) }
                }
            }
        }
    }

    func hasCodes(for id: UUID) async -> Bool {
        guard let item = previews.first(where: { $0.reference.sessionID == id }) else { return false }
        await item.qrTask?.value
        return item.state.showCodes != nil && !item.state.editing
    }

    func beginDrag(for id: UUID, newGesture: Bool = false) -> PreviewDragSource? {
        guard !capturing, let item = previews.first(where: { $0.reference.sessionID == id }),
              item.depth == 0, !item.acting, !item.state.editing, item.recording?.busy != true else { return nil }
        // SwiftUI can install a new surface before dismantling the previous
        // one. A fresh physical press can supersede a missing end callback.
        if newGesture { item.dragSource?.finish(.copy) }
        guard !item.dragging, let attachment = item.drag() else { return nil }
        let source = PreviewDragSource(attachment) { [weak self, weak item] completed in
            guard let self, let item, item.dragSource === completed else { return }
            item.dragSource = nil
            guard previews.contains(where: { $0 === item }) else { return }
            if let panel = item.panel {
                setHover(!capturing && item.depth == 0 && panel.frame.contains(NSEvent.mouseLocation), for: item)
            }
            schedule(item)
        }
        item.dragSource = source
        pauseTimer(item)
        return source
    }

    var comparisonBlocked: ((ShotReference) -> Void)?
    var comparisonEnabled = false {
        didSet {
            guard comparisonEnabled != oldValue else { return }
            for preview in previews {
                preview.state.comparison = .entry(enabled: comparisonEnabled, excluded: preview.reference.excluded,
                                                  recording: preview.recording != nil)
            }
        }
    }
    private var capturing = false
    var canRestorePreview: Bool { !capturing }
    private var seconds = PreviewTiming.defaultSeconds
    private var pins: [UUID: PinnedImage] = [:]
    var hasPins: Bool { !pins.isEmpty }
    var hasVisiblePins: Bool { pins.count > collapsedPins.count }
    var assistantAnchor: (() -> CGPoint?)?
    var statusItemAnchor: (() -> CGPoint?)?
    var onCollapsedPinsChanged: (() -> Void)?
    @Published private(set) var collapsedPins: [AssistantPin] = []
    private var interruptedFlights: Set<CGWindowID> = []
    var hasCollapsedPins: Bool { !collapsedPins.isEmpty }
    var hasPendingPreview: Bool {
        previews.contains { $0.state.outcome.needsOutput || $0.recording?.hasUnsavedEdits == true }
    }
    var previewIDs: [UUID] { previews.map(\.reference.sessionID) }

    var hasBusyRecording: Bool { previews.contains { $0.recording?.busy == true } }
    private var editingPreview: Preview? { previews.first { $0.recording == nil && $0.state.editing } }
    var editingPreviewID: UUID? { editingPreview?.reference.sessionID }

    // The editor may be opened through history, with a different session ID
    // for the same record. Screenshots without history keep their session ID.
    @discardableResult
    func beginEditing(_ reference: ShotReference, restore: @escaping (ClipRecord?) -> Void = { _ in }) -> Bool {
        if let old = editingPreview, old.reference.pinID != reference.pinID {
            endEditing(old.reference)
        }
        guard let item = previews.first(where: { $0.reference.pinID == reference.pinID }) else { return false }
        if item.showingCodes { qrPreview.close() }
        item.dragSource?.finish(.copy)
        item.restoreEditor = restore
        item.state.editing = true
        item.state.hovered = false
        pauseTimer(item)
        arrange()
        return true
    }

    // Only the matching front card may bring its still-live editor back.
    // Bypass the normal preview actions, which reload or export the original.
    func restoreEditingPreview(_ id: UUID) {
        guard !capturing, let item = editingPreview, item.reference.sessionID == id,
              item.depth == 0, !item.acting else { return }
        item.restoreEditor?(item.record)
    }

    func endEditing(_ reference: ShotReference) {
        guard let item = editingPreview, item.reference.pinID == reference.pinID else { return }
        item.restoreEditor = nil
        item.state.editing = false
        arrange()
        schedule(item)
    }

    // A save dialog can outlive neighboring previews. Track their identities
    // instead of a stale array offset, without retaining any previous pixels.
    struct EditSlot {
        fileprivate let display: CGDirectDisplayID
        fileprivate let older: Set<UUID>
    }

    func previewSlot(matching reference: ShotReference) -> EditSlot? {
        guard let i = previews.firstIndex(where: { $0.reference.pinID == reference.pinID }) else { return nil }
        return EditSlot(display: previews[i].display,
                        older: Set(previews.dropFirst(i + 1).map(\.reference.sessionID)))
    }

    private func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    // All previews leave the screen during capture. Starting a new capture
    // never replaces an older pending image or resets its lifetime.
    func suspendForCapture() {
        recent.dismiss()
        guard !capturing else { return }
        capturing = true
        interruptedFlights = CaptureWindowID.collect(pins.values.compactMap(\.flight)) { _ in true }
        for pin in pins.values {
            pin.hideControls(true)
            pin.stopFlight()
        }
        qrPreview.close()
        for item in previews {
            item.dragSource?.finish(.copy)
            pauseTimer(item)
            item.state.playback?.stop()
            item.panel?.orderOut(nil)
        }
    }

    // Fail closed if a callback lost its capture session or AppKit did
    // not order out a preview. Keep visible pins in the shot, but exclude any
    // collapsed pins or transient flights still present in a stale snapshot.
    func hiddenPreviews() throws -> Set<CGWindowID> {
        let hidden = previews.compactMap(\.panel) + collapsedPins.compactMap { pins[$0.id]?.panel }
        guard capturing, !qrPreview.isVisible, !hidden.contains(where: \.isVisible) else {
            throw CaptureVisibility.Failure.previews
        }
        return CaptureWindowID.collect(hidden) { _ in true }.union(interruptedFlights)
    }

    func finishCapture() {
        guard capturing else { return }
        capturing = false
        interruptedFlights.removeAll()
        for pin in pins.values { pin.hideControls(false) }
        arrange()
        for item in previews { schedule(item) }
    }

    func preview(_ image: NSImage, on screen: NSScreen?, outcome: CaptureOutcome, seconds: Int,
                 reference: ShotReference, record: ClipRecord?, recording: RecordingDraft? = nil, replacing slot: EditSlot? = nil,
                 restoring: Bool = false,
                 qr: QRSource? = nil, drag: @escaping () -> PreviewAttachment?, action: @escaping (PreviewAction) -> Bool) {
        self.seconds = seconds
        let state = CaptureCardState(outcome: outcome)
        state.comparison = .entry(enabled: comparisonEnabled, excluded: reference.excluded, recording: recording != nil)
        let display = slot?.display ?? (screen ?? NSScreen.main).map(displayID) ?? 0
        let backingScale = availableScreens().first { displayID($0) == display }?.backingScaleFactor
            ?? screen?.backingScaleFactor ?? 2
        let item = Preview(display: display, reference: reference, record: record, state: state,
                           thumbnail: Self.thumbnail(image, backingScale: backingScale), drag: drag, action: action)
        item.recording = recording
        state.recording = recording?.info
        if recording != nil {
            state.togglePlayback = { [weak self] in self?.togglePlayback(reference.sessionID) }
        }
        // A committed edit may return with the same identifier. Do not leave
        // an obsolete revision visible behind the new, potentially redacted one.
        remove(where: { $0.reference.sessionID == reference.sessionID ||
            (record != nil && $0.record?.id == record?.id && $0.record != record) }, reflow: false)
        let position: Int
        if restoring {
            position = previews.firstIndex { $0.reference.capturedAt < reference.capturedAt } ?? previews.endIndex
        } else if let slot {
            position = previews.firstIndex { slot.older.contains($0.reference.sessionID) } ?? previews.endIndex
        } else { position = 0 }
        previews.insert(item, at: position)
        if let qr, recording == nil, let pixels = StillFormat.pixels(of: image) {
            scan(pixels, item: item, source: qr)
        }
        arrange()
        schedule(item)
    }

    // Only the visible face of a stack can play. A new preview never starts
    // playback implicitly or sends an existing cut to the editor.
    func togglePlayback(_ id: UUID) {
        guard !capturing, let item = previews.first(where: { $0.reference.sessionID == id }),
              item.depth == 0, !item.acting, !item.state.editing, let draft = item.recording,
              draft.info.phase == .ready, !draft.busy, draft.canReadSource, let playback = draft.playback else { return }
        for other in previews where other !== item { other.state.playback?.pause() }
        playback.toggle()
    }

    func refreshRecording(_ draft: RecordingDraft, thumbnail: NSImage?) {
        guard let item = previews.first(where: { $0.recording === draft }) else { return }
        if let thumbnail {
            let scale = availableScreens().first { displayID($0) == item.display }?.backingScaleFactor ?? 2
            item.state.poster = Self.thumbnail(thumbnail, backingScale: scale)
        }
        if item.state.playback !== draft.playback { item.state.playback = draft.playback }
        item.state.recording = draft.info
        item.state.editing = draft.editor != nil
        if item.state.editing { item.state.hovered = false }
        arrange()
    }

    // Resample directly to the final pixel grid. The previous fill-sized
    // bitmap was scaled down a second time when presented with scaledToFit.
    static func thumbnail(_ image: NSImage, backingScale: CGFloat) -> NSImage {
        guard let source = StillFormat.pixels(of: image) else { return image }
        let displayScale = max(backingScale, 1)
        let target = CapturePreviewLayout.size
        let scale = min(1, displayScale * target.width / CGFloat(source.width),
                           displayScale * target.height / CGFloat(source.height))
        let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(source.height) * scale).rounded()))
        let logical = CGSize(width: CGFloat(width) / displayScale, height: CGFloat(height) / displayScale)
        if scale == 1 { return StillFormat.image(source, logicalSize: logical) }
        let rgb = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: rgb ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(source, in: .init(x: 0, y: 0, width: width, height: height))
        guard let small = context.makeImage() else { return image }
        return StillFormat.image(small, logicalSize: logical)
    }

    // Only create windows for the visible column and at most three exposed
    // edges of a stack. Hidden entries keep their own commands and timers.
    func arrange() {
        guard !capturing, !previews.isEmpty else { return }
        let connected = availableScreens()
        guard let main = connected.first else { return }
        var screens: [CGDirectDisplayID: CGRect] = [:]
        for display in connected { screens[displayID(display)] = display.visibleFrame }
        for item in previews where screens[item.display] == nil { item.display = displayID(main) }
        for (id, items) in Dictionary(grouping: previews, by: \.display) {
            let placements = CapturePreviewLayout.placements(count: items.count, in: screens[id] ?? main.visibleFrame,
                                                             onLeft: previewOnLeft)
            for index in items.indices.reversed() {
                let item = items[index]
                guard index < placements.count else {
                    if item.depth < 4 || item.panel != nil { disposeWindow(item) }
                    item.depth = 4
                    continue
                }
                let slot = placements[index]
                item.depth = slot.depth
                if slot.depth > 0 {
                    item.dragSource?.finish(.copy)
                    item.state.playback?.stop()
                }
                if item.state.sheetInset != slot.sheetInset { item.state.sheetInset = slot.sheetInset }
                let panel = item.panel ?? makeWindow(for: item, frame: slot.frame)
                if panel.frame != slot.frame { panel.setFrame(slot.frame, display: true) }
                // A dimmed front card remains a shortcut to its editor.
                panel.ignoresMouseEvents = slot.depth > 0
                panel.hasShadow = slot.depth == 0 || slot.depth == 3
                if item.state.stackCount != slot.stackCount { item.state.stackCount = slot.stackCount }
                panel.orderFrontRegardless()
                setHover(slot.depth == 0 && slot.frame.contains(NSEvent.mouseLocation), for: item)
            }
        }
    }

    // Recheck the current state, even if the menu was opened before the
    // capture was retired, protected, or sent to the editor.
    private func perform(_ kind: PreviewAction, on item: Preview) {
        guard item.depth == 0, !item.state.editing, !item.acting, !capturing,
              previews.contains(where: { $0 === item }) else { return }
        if kind == .compare {
            guard item.state.comparison != .hidden else { return }
            guard !item.reference.excluded else { comparisonBlocked?(item.reference); return }
        }
        if let recording = item.recording {
            guard !recording.busy, kind.availableForRecording(recording.info.phase) else { return }
        }
        item.acting = true
        pauseTimer(item)
        let success = item.action(kind)
        item.acting = false
        guard previews.contains(where: { $0 === item }) else { return }
        if success && kind != .edit && kind != .compare && !(item.recording != nil && kind == .copy) {
            remove { $0 === item }
        } else {
            if item.recording == nil, kind == .copy, item.state.outcome.copyStatus == nil {
                item.state.outcome.copyFailed = true
            }
            schedule(item)
        }
    }

    func screenshotMenu(for id: UUID) -> NSMenu? {
        guard !capturing, let item = previews.first(where: { $0.reference.sessionID == id }),
              item.depth == 0, !item.state.editing, !item.acting, item.recording == nil else { return nil }
        let menu = ScreenshotMenu()
        menu.autoenablesItems = false
        menu.choose = { [weak self, weak item] command in
            if let item { self?.perform(command, on: item) }
        }
        menu.add(.edit, "编辑截图", "pencil", "e")
        switch item.state.comparison {
        case .available: menu.add(.compare, "截图对照", "rectangle.split.2x1", "d")
        case .excluded: menu.add(.compare, PreviewComparison.restrictedTitle, "lock", "", enabled: false)
        case .hidden: break
        }
        menu.addItem(.separator())
        menu.add(.copy, "复制截图", "doc.on.doc", "c")
        menu.add(.save, "保存图片…", "square.and.arrow.down", "s")
        menu.add(.pin, "置顶贴图", "pin", "p")
        return menu
    }

    private func makeWindow(for item: Preview, frame: CGRect) -> FloatingImagePanel {
        let panel = FloatingImagePanel(frame: frame)
        item.panel = panel
        let run: (PreviewAction) -> Void = { [weak self, weak item] kind in
            if let item { self?.perform(kind, on: item) }
        }
        panel.showScreenshotMenu = { [weak self, weak item] event, view in
            guard let self, let item, let menu = screenshotMenu(for: item.reference.sessionID) else { return false }
            item.showingMenu = true
            pauseTimer(item)
            NSMenu.popUpContextMenu(menu, with: event, for: view)
            item.showingMenu = false
            if previews.contains(where: { $0 === item }) { schedule(item) }
            return true
        }
        let dismiss: () -> Void = { [weak self, weak item] in
            guard let item else { return }
            self?.dismissPreview(item.reference.sessionID, all: false)
        }
        let closeButton: () -> Void = { [weak self, weak item] in
            guard let item else { return }
            let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
            self?.dismissPreview(item.reference.sessionID, all: flags.contains(.option),
                                 stack: flags.contains(.shift) && item.state.stackCount > 1)
        }
        let card = CaptureCard(image: item.thumbnail, state: item.state, drag: { [weak self, weak item] in
            guard let self, let item, previews.contains(where: { $0 === item }) else { return nil }
            return beginDrag(for: item.reference.sessionID, newGesture: true)
        }, action: run,
                               dismiss: closeButton, restore: { [weak self, weak item] in
            if let recording = item?.recording { recording.edit() }
            else if let item { self?.restoreEditingPreview(item.reference.sessionID) }
        }, cycle: { [weak self, weak item] backwards in
            if let item { self?.cycleStack(from: item.reference.sessionID, backwards: backwards) }
        })
        let host = FloatingHost(rootView: card)
        host.sizingOptions = []
        host.trackPreview { [weak self, weak item] inside in
            guard let self, let item, !capturing else { return }
            setHover(inside && item.depth == 0, for: item)
        }
        panel.contentView = host
        panel.dismiss = dismiss
        panel.keyboardFocus = { [weak self, weak item] in
            if let item { self?.schedule(item) }
        }
        panel.command = { [weak item] key in
            switch key {
            case "c": run(.copy)
            case "e": run(.edit)
            case "d" where item?.state.comparison == .available: run(.compare)
            case "s": run(.save)
            case "p": run(.pin)
            default: return false
            }
            return true
        }
        return panel
    }

    private func setHover(_ value: Bool, for item: Preview) {
        let hovered = value && !item.state.editing
        guard hovered != item.state.hovered else { return }
        item.state.hovered = hovered
        schedule(item)
    }

    func cycleStack(from id: UUID, backwards: Bool = false) {
        guard !capturing, let index = previews.firstIndex(where: { $0.reference.sessionID == id }),
              !previews[index].acting else { return }
        let item = previews[index]
        guard let last = previews.lastIndex(where: { $0.display == item.display }), last > index else { return }
        if backwards {
            let previous = previews.remove(at: last)
            previews.insert(previous, at: index)
        } else {
            previews.remove(at: index)
            previews.insert(item, at: last)
        }
        arrange()
    }

    func changeDuration(to value: Int) {
        seconds = value
        for item in previews {
            stopTimer(item)
            item.remaining = nil
            schedule(item)
        }
    }

    // Hover, keyboard focus, capture and editing may overlap. Save the remaining
    // lifetime once and consume it only when the last interaction ends.
    private func pauseTimer(_ item: Preview) {
        if let deadline = item.deadline {
            item.remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        }
        stopTimer(item)
    }

    private func stopTimer(_ item: Preview) {
        item.timer?.cancel()
        item.timer = nil
        item.deadline = nil
    }

    private func schedule(_ item: Preview) {
        guard item.recording == nil, item.state.outcome.shouldTimeOut(seconds: seconds,
                    interacting: capturing || item.acting || item.dragging || item.showingCodes ||
                        item.showingMenu || item.state.editing ||
                        item.state.hovered || item.panel?.isKeyWindow == true) else {
            pauseTimer(item)
            return
        }
        guard item.timer == nil else { return }
        let delay = item.remaining ?? TimeInterval(seconds)
        item.remaining = nil
        item.deadline = ProcessInfo.processInfo.systemUptime + delay
        item.timer = Task { @MainActor [weak self, weak item] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, let item, !Task.isCancelled, !item.state.editing else { return }
            if let panel = item.panel, panel.isVisible, item.depth == 0, panel.frame.contains(NSEvent.mouseLocation) {
                self.setHover(true, for: item)
                return
            }
            self.remove { $0 === item }
        }
    }

    func dismissPreview(_ id: UUID, all: Bool, stack: Bool = false) {
        guard !capturing, let index = previews.firstIndex(where: { $0.reference.sessionID == id }) else { return }
        let item = previews[index]
        guard !item.acting, all || !item.state.editing else { return }
        // The stack starts at its face. Exclude newer individual slots, other
        // displays and previews with an active editor or outstanding action.
        let selected = all ? previews : stack ? previews[index...].filter {
            $0.display == item.display && !$0.state.editing && !$0.acting && !$0.dragging
        } : [item]
        dismiss(selected, all: all)
    }

    private func dismiss(_ selected: [Preview], all: Bool) {
        guard !selected.isEmpty, !selected.contains(where: { $0.waitingToDismiss }) else { return }
        let drafts = selected.compactMap(\.recording)
        guard !drafts.contains(where: { $0.busy }) else { return }
        // Done is already writing this revision. Resolve its real outcome
        // before asking about lost work. Never include a later arrival.
        let writing = drafts.filter { $0.recordingClipboard.writingHistory }
        if !writing.isEmpty {
            let editing = Set(selected.filter { $0.state.editing }.map(ObjectIdentifier.init))
            selected.forEach { $0.waitingToDismiss = true }
            Task { [weak self] in
                for draft in writing { await draft.recordingClipboard.waitForUpdate() }
                selected.forEach { $0.waitingToDismiss = false }
                guard let self, !capturing else { return }
                let remaining = selected.filter { item in
                    self.previews.contains { $0 === item } && !item.acting && !item.dragging &&
                    (!item.state.editing || editing.contains(ObjectIdentifier(item)))
                }
                dismiss(remaining, all: all)
            }
            return
        }
        // A clean front card says nothing about the cards underneath it.
        // Ask once before removing any member, and never retire an export.
        if let dirty = drafts.first(where: { $0.hasUnsavedEdits }),
           !dirty.confirmDismiss(multiple: selected.count > 1) { return }
        guard !drafts.contains(where: { $0.busy }) else { return }
        // A new result arriving during a discard prompt was never confirmed.
        let confirmed = Set(selected.map(ObjectIdentifier.init))
        remove(userDismissed: true) { confirmed.contains(ObjectIdentifier($0)) && (all || (!$0.state.editing && !$0.acting)) }
    }

    func closeAllPreviews() {
        recent.dismiss()
        unsavedOriginals.removeAll()
        remove { _ in true }
    }

    func closePreview(matching reference: ShotReference) {
        remove { $0.reference.pinID == reference.pinID }
    }

    func removeInvalidPreviews(_ isValid: (ClipRecord) -> Bool) {
        recent.invalidateRecords(unless: isValid)
        remove { item in item.record.map { !isValid($0) } ?? (item.recording?.canReadSource == false) }
    }

    private func disposeWindow(_ item: Preview) {
        item.dragSource?.finish(.copy)
        item.state.playback?.stop()
        let old = item.panel
        item.panel = nil
        old?.dispose()
        setHover(false, for: item)
    }

    private func remove(userDismissed: Bool = false, where predicate: (Preview) -> Bool, reflow: Bool = true) {
        let retired = previews.filter(predicate)
        guard !retired.isEmpty else { return }
        let ids = Set(retired.map(\.reference.sessionID))
        previews.removeAll { ids.contains($0.reference.sessionID) }
        for item in retired {
            item.qrTask?.cancel()
            item.state.showCodes = nil
            if item.showingCodes { qrPreview.close() }
            item.recording?.retire(userDismissed: userDismissed)
            item.recording = nil
            disposeWindow(item)
            stopTimer(item)
        }
        if reflow { arrange() }
    }

    @discardableResult
    func pin(_ image: NSImage, id: UUID?) -> UUID {
        let screens = availableScreens()
        let visible = screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.visibleFrame
            ?? screens.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let token = UUID()
        let pin = PinnedImage(image: image, record: id, visible: visible, offset: CGFloat(pins.count % 7) * 24)
        pins[token] = pin
        pin.hideControls(capturing)
        pin.show(collapse: { [weak self] in self?.collapsePin(token) }, close: { [weak self] in
            guard let self else { return }
            guard let removed = pins.removeValue(forKey: token) else { return }
            removed.dispose()
            collapsedPins.removeAll { $0.id == token }
            onCollapsedPinsChanged?()
        })
        onCollapsedPinsChanged?()
        return token
    }

    func collapsePin(_ token: UUID) {
        guard !capturing, pins[token]?.isPresented == true else { return }
        collapsePins([token])
    }

    func collapseAllPins() {
        guard !capturing, hasVisiblePins else { return }
        // Store front to back so a batch restore keeps overlapping windows in order.
        let windows = NSWindow.windowNumbers(options: []) ?? []
        var rank = [Int: Int]()
        for (index, number) in windows.enumerated() { rank[number.intValue] = index }
        let visible = pins.filter { $0.value.isPresented }.sorted {
            (rank[$0.value.presentedWindowNumber] ?? .max) < (rank[$1.value.presentedWindowNumber] ?? .max)
        }
        collapsePins(visible.map(\.key))
    }

    // Sample the current anchor once per batch. Reversals keep their in-flight
    // anchor, even if the user has since moved or hidden the assistant.
    private func pinAnchor(for batch: [AssistantPin]) -> PinAnchor? {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              batch.contains(where: { pins[$0.id]?.flight == nil }) else { return nil }
        if let point = assistantAnchor?() { return PinAnchor(point: point, menu: false) }
        guard let point = statusItemAnchor?() else { return nil }
        return PinAnchor(point: point, menu: true)
    }

    private func collapsePins(_ tokens: [UUID]) {
        guard !tokens.isEmpty else { return }
        // Finish preparing thumbnails before starting the first animation.
        let batch = tokens.compactMap { token -> AssistantPin? in
            guard let pin = pins[token] else { return nil }
            let screen = pin.panel.screen
            let position = AssistantPinPosition(frame: pin.panel.frame, display: screen.map(displayID),
                                                visible: screen?.visibleFrame)
            return AssistantPin(id: token, position: position, image: pin.image)
        }
        collapsedPins.insert(contentsOf: batch, at: 0)
        let target = pinAnchor(for: batch)
        for item in batch.reversed() { pins[item.id]?.collapse(toward: target) }
        onCollapsedPinsChanged?()
    }

    private func restorePin(_ token: UUID) {
        guard !capturing, let index = collapsedPins.firstIndex(where: { $0.id == token }) else { return }
        restorePins([collapsedPins.remove(at: index)])
    }

    func restoreAllPins() {
        guard !capturing, hasCollapsedPins else { return }
        let batch = collapsedPins
        collapsedPins.removeAll()
        restorePins(batch)
    }

    private func restorePins(_ batch: [AssistantPin]) {
        let screens = availableScreens()
        let anchor = pinAnchor(for: batch)
        for item in batch.reversed() {
            let screen = screens.first { displayID($0) == item.position.display } ?? screens.first
            pins[item.id]?.restore(item.position, in: screen?.visibleFrame, from: anchor)
        }
        onCollapsedPinsChanged?()
    }

    func collapsedPinMenu() -> NSMenu {
        let menu = NSMenu()
        for (index, pin) in collapsedPins.enumerated() {
            let item = menu.addItem(withTitle: pin.title(index + 1), action: #selector(restorePinItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pin.id
            if let image = pin.thumbnail.copy() as? NSImage {
                let scale = 32 / max(1, image.size.width, image.size.height)
                image.size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                item.image = image
            }
        }
        return menu
    }

    @objc private func restorePinItem(_ sender: NSMenuItem) {
        if let token = sender.representedObject as? UUID { restorePin(token) }
    }

    func pinStrip(scale: CGFloat = 1, onCommand: ((AssistantAction) -> Void)? = nil,
                  onRestore: @escaping () -> Void) -> NSView {
        guard hasCollapsedPins || (onCommand != nil && hasVisiblePins) else { return NSView(frame: .zero) }
        func command(_ action: AssistantAction, available: Bool) -> (() -> Void)? {
            guard available, let onCommand else { return nil }
            return { onCommand(action) }
        }
        let strip = AssistantPinStrip(
            pins: collapsedPins, scale: scale,
            collapseAll: command(.collapsePins, available: hasVisiblePins),
            restoreAll: command(.restorePins, available: hasCollapsedPins)
        ) { [weak self] token in
            onRestore()
            self?.restorePin(token)
        }
        let host = FloatingHost(rootView: strip)
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: strip.size)
        return host
    }

    func updatePins(id: UUID, image: NSImage) {
        var changed = false
        for (token, pin) in pins where pin.record == id {
            pin.replace(image)
            if let index = collapsedPins.firstIndex(where: { $0.id == token }) {
                collapsedPins[index] = AssistantPin(id: token, position: collapsedPins[index].position, image: image)
                changed = true
            }
        }
        if changed { onCollapsedPinsChanged?() }
    }

    func closePins() {
        guard hasPins else { return }
        for pin in pins.values { pin.dispose() }
        pins.removeAll()
        collapsedPins.removeAll()
        onCollapsedPinsChanged?()
    }
}

// The app is normally in the background when the user clicks the preview.
private final class FloatingHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // A screenshot usually appears over another active application. Track the
    // entire panel even while inactive, without taking focus or monitoring input globally.
    private var previewHover: ((Bool) -> Void)?
    private var previewArea: NSTrackingArea?

    func trackPreview(_ hover: @escaping (Bool) -> Void) {
        previewHover = hover
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        previewArea = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === previewArea { previewHover?(true) }
        else { super.mouseEntered(with: event) }
    }

    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === previewArea { previewHover?(false) }
        else { super.mouseExited(with: event) }
    }
}

private final class ScreenshotMenu: NSMenu {
    var choose: ((PreviewAction) -> Void)?

    func add(_ command: PreviewAction, _ name: String, _ icon: String, _ key: String, enabled: Bool = true) {
        let item = addItem(withTitle: name, action: #selector(chooseItem(_:)), keyEquivalent: key)
        item.target = self
        item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
        item.representedObject = command
        item.isEnabled = enabled
    }

    @objc private func chooseItem(_ sender: NSMenuItem) {
        guard sender.isEnabled, let command = sender.representedObject as? PreviewAction else { return }
        choose?(command)
    }
}

private final class FloatingImagePanel: NSPanel {
    var showScreenshotMenu: ((NSEvent, NSView) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
           let contentView, showScreenshotMenu?(event, contentView) == true { return }
        super.sendEvent(event)
    }

    var dismiss: (() -> Void)?
    var command: ((String) -> Bool)?
    var keyboardFocus: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        animationBehavior = .none
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isRestorable = false
        isExcludedFromWindowsMenu = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        setFrame(frame, display: false)
    }

    override func becomeKey() { super.becomeKey(); keyboardFocus?() }
    override func resignKey() { super.resignKey(); keyboardFocus?() }
    override func cancelOperation(_ sender: Any?) { dismiss?() }
    override func performClose(_ sender: Any?) { dismiss?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, event.modifierFlags.contains(.command), let key = event.charactersIgnoringModifiers {
            if key == "w" { dismiss?(); return true }
            if command?(key) == true { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    func dispose() {
        keyboardFocus = nil
        showScreenshotMenu = nil
        command = nil
        dismiss = nil
        orderOut(nil)
        contentView = nil
        close()
    }
}

struct CaptureCard: View {
    private let baseImage: NSImage
    private var image: NSImage { state.poster ?? baseImage }
    @ObservedObject private var state: CaptureCardState
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    private var retry: Bool { state.outcome.copyFailed && state.outcome.copyStatus == nil }
    private let drag: (() -> PreviewDragSource?)?
    let action: (PreviewAction) -> Void
    let dismiss: () -> Void
    private let restore: () -> Void
    private let cycle: (Bool) -> Void

    private var highlight: (action: PreviewAction, pressed: Bool)?

    init(image: NSImage, copyStatus: ShotCopyStatus?, copyFailed: Bool = false,
         hovered: Bool = false, stackCount: Int = 0, editing: Bool = false, canCompare: Bool = false,
         showCodes: (() -> Void)? = nil, drag: (() -> PreviewDragSource?)? = nil,
         highlight: (action: PreviewAction, pressed: Bool)? = nil,
         recording: RecordingInfo? = nil, playback: RecordingPlayback? = nil, action: @escaping (PreviewAction) -> Void, dismiss: @escaping () -> Void) {
        let outcome = CaptureOutcome(copyStatus: copyStatus, copyFailed: copyFailed)
        let state = CaptureCardState(outcome: outcome)
        state.comparison = .entry(enabled: canCompare, excluded: copyStatus == .excluded, recording: recording != nil)
        state.editing = editing
        state.hovered = hovered && !editing
        state.stackCount = stackCount
        state.showCodes = showCodes
        state.recording = recording
        state.playback = playback
        state.togglePlayback = { [weak playback] in playback?.toggle() }
        self.init(image: image, state: state, drag: drag, action: action, dismiss: dismiss, restore: {}, cycle: { _ in })
        self.highlight = highlight
    }

    fileprivate init(image: NSImage, state: CaptureCardState, drag: (() -> PreviewDragSource?)?,
                     action: @escaping (PreviewAction) -> Void, dismiss: @escaping () -> Void,
                     restore: @escaping () -> Void, cycle: @escaping (Bool) -> Void) {
        self.baseImage = image
        self.state = state
        self.drag = drag
        self.action = action
        self.dismiss = dismiss
        self.restore = restore
        self.cycle = cycle
    }

    private var thumbnail: some View {
        Image(nsImage: image).renderingMode(.original)
            .resizable().interpolation(.high).scaledToFit()
            .frame(maxWidth: image.size.width, maxHeight: image.size.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
    }

    /// Don't depend on a live blur effect to hide a source that may be undergoing
    /// redaction. Only a low-frequency color field enters the editing card.
    private static func editingColors(_ image: NSImage) -> CGImage? {
        guard let source = StillFormat.pixels(of: image),
              let context = CGContext(data: nil, width: 12, height: 8, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: .init(x: 0, y: 0, width: 12, height: 8))
        return context.makeImage()
    }

    @ViewBuilder private var preview: some View {
        if state.editing {
            // No drag source or accessibility export actions on the original
            // image while the user may be covering sensitive information.
            Button(action: restore) {
                ZStack {
                    KP.canvas
                    if !opaque, let colors = Self.editingColors(image) {
                        Image(decorative: colors, scale: 1)
                            .resizable().interpolation(.high).blur(radius: 9, opaque: true)
                    }
                }
                .contentShape(Rectangle())
            }
                .buttonStyle(.plain)
                .accessibilityLabel("返回编辑器")
                .help("点按返回编辑器")
        } else if let media = state.recording, media.phase == .ready {
            if let playback = state.playback {
                PlayingCard(playback: playback, image: image, label: media.label,
                            hover: state.hovered, toggle: { state.togglePlayback?() })
                    .accessibilityAction(named: Text(editTitle)) { action(.edit) }
                    .accessibilityAction(named: "复制文件") { action(.copy) }
                    .accessibilityAction(named: "保存录制") { action(.save) }
                    .accessibilityAction(named: "关闭预览", dismiss)
            } else {
                // Isolated layout rendering without a media file.
                thumbnail.overlay(alignment: .bottomLeading) {
                    PlaybackBadge(label: media.label, playing: false, compact: state.hovered)
                }
            }
        } else if let media = state.recording {
            Button { action(.save) } label: { thumbnail }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(media.label))
                .disabled(media.phase != .originalOnly)
        } else {
            Button { action(.edit) } label: { thumbnail }
                .buttonStyle(.plain)
                .accessibilityLabel("截图预览，点击编辑")
                .accessibilityAction(named: "复制") { action(.copy) }
                .accessibilityAction(named: "保存") { action(.save) }
                .accessibilityActions {
                    if state.comparison == .available { Button("截图对照") { action(.compare) } }
                }
                .accessibilityAction(named: "置顶贴图") { action(.pin) }
                .accessibilityAction(named: "关闭预览", dismiss)

        }
    }

    @ViewBuilder var body: some View {
        let edge = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if let inset = state.sheetInset {
            edge.fill(KP.canvas)
                .overlay(edge.strokeBorder(.primary.opacity(0.14)))
                .padding(.horizontal, inset)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            preview
                .overlay {
                    if !state.editing, let drag, state.recording == nil || state.recording?.phase == .ready {
                        PreviewDragSurface(image: image, click: {
                            if state.recording == nil { action(.edit) }
                            else if state.recording?.phase == .ready { state.togglePlayback?() }
                        }, begin: drag)
                    }
                }
                .background {
                    // A neutral letterbox keeps the poster legible and the original
                    // thumbnail is always visible at the same scale on hover.
                    KP.canvas
                    if !state.editing && state.recording == nil && !opaque {
                        GeometryReader { area in
                            Image(nsImage: image).renderingMode(.original).resizable()
                                .scaledToFill().frame(width: area.size.width, height: area.size.height)
                                .clipped().blur(radius: 14, opaque: true)
                                .overlay(KP.canvas.opacity(0.35))
                        }.allowsHitTesting(false)
                    }
                }
                .overlay {
                    if state.editing {
                        ZStack {
                            Color(red: 0.16, green: 0.19, blue: 0.26).opacity(opaque ? 1 : 0.32)
                            Label("返回编辑器", systemImage: "arrow.uturn.backward")
                                .font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 13).frame(height: 32)
                                .modifier(PreviewPlate())
                        }.allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let media = state.recording, media.phase != .ready, !state.editing,
                       !state.hovered || media.phase != .originalOnly {
                        Label(media.label, systemImage: "film")
                            .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            .padding(.horizontal, 10).frame(height: 30)
                            .modifier(PreviewPlate()).padding(9).allowsHitTesting(false)
                    }
                }
                .overlay {
                    if state.hovered && !state.editing {
                        if let media = state.recording {
                            if media.phase == .ready || media.phase == .originalOnly {
                                recordingTools(ready: media.phase == .ready)
                            }
                        } else {
                            GeometryReader { controls(in: $0.size) }
                        }
                    }
                }
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 6) {
                        if !state.editing, let open = state.showCodes {
                            Button(action: open) {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(.system(size: 17, weight: .medium))
                                    .frame(width: 32, height: 32)
                                    .modifier(PreviewPlate()).contentShape(Circle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel("查看二维码").help("查看二维码")
                        }
                        // Editing disables hover actions, but the other cards are still accessible.
                        if state.stackCount > 1 {
                            HStack(spacing: 0) {
                                if state.hovered || state.editing {
                                    Button { cycle(true) } label: {
                                        Image(systemName: "chevron.left")
                                            .frame(width: 26, height: 32).contentShape(Rectangle())
                                    }.accessibilityLabel("上一项").help("上一项")
                                }
                                Button { cycle(false) } label: {
                                    HStack(spacing: 4) {
                                        if !state.hovered && !state.editing { Image(systemName: "square.stack") }
                                        Text(String(state.stackCount)).monospacedDigit()
                                        if state.hovered || state.editing { Image(systemName: "chevron.right") }
                                    }.padding(.trailing, 9).padding(.leading, state.hovered || state.editing ? 0 : 9)
                                        .frame(height: state.hovered || state.editing ? 32 : 24).contentShape(Rectangle())
                                }.accessibilityLabel("共 \(state.stackCount) 项，查看下一项").help("下一项")
                            }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).modifier(PreviewPlate())
                        }
                    }.padding(8)
                }
                .accessibilityActions {
                    if state.stackCount > 1 {
                        Button("上一项") { cycle(true) }
                        Button("共 \(state.stackCount) 项，查看下一项") { cycle(false) }
                    }
                }
                .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: state.hovered)
                .clipShape(edge)
                .overlay(edge.strokeBorder(.primary.opacity(0.12), lineWidth: 1).allowsHitTesting(false))
        }
    }

    private func recordingTools(ready: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 0) {
            closeButton().modifier(PreviewPlate()).padding(.top, 8).padding(.trailing, 8)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                if ready {
                    editTool()
                    tool(.copy, "复制文件", shortcut: "C") {
                        Image(systemName: "doc.on.doc")
                    }
                }
                tool(.save, "保存录制", shortcut: "S") {
                    KPActionIcon(.save, size: 15)
                }
            }
            .fixedSize()
            .font(.system(size: 14, weight: .medium))
            .modifier(PreviewPlate())
            .padding(.trailing, 11).padding(.bottom, 11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    private var editTitle: String {
        guard let media = state.recording else { return "编辑截图" }
        return media.format == .gif ? "编辑 GIF" : "编辑视频"
    }

    private func editTool(side: CGFloat = 34) -> some View {
        tool(.edit, editTitle, shortcut: "E", side: side) {
            KPActionIcon(.edit, size: 15)
        }
    }

    private func controls(in size: CGSize) -> some View {
        let vertical = size.width < 200 && size.height >= 200
        let compact = vertical || size.height < 94
        // Square, contiguous hit areas place the first and last icon exactly
        // at the centres of the capsule's end caps, in either orientation.
        let count = (state.comparison != .hidden ? 5 : 4) + (compact ? 1 : 0)
        let margin: CGFloat = compact ? 6 : 8
        let length = (vertical ? size.height : size.width) - 2 * margin
        let side = min(34, max(1, floor(length / CGFloat(count))))
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return ZStack(alignment: .topTrailing) {
            if !compact {
                HStack {
                    if retry && state.stackCount <= 1 && state.showCodes == nil {
                        Label("复制失败", systemImage: "exclamationmark.circle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10).frame(height: 28)
                            .modifier(PreviewPlate())
                            .allowsHitTesting(false)
                    }
                    Spacer()
                    closeButton().modifier(PreviewPlate())
                }
            }
            layout {
                editTool(side: side)
                if state.comparison == .available {
                    tool(.compare, "截图对照", shortcut: "D", side: side) {
                        Image(systemName: "rectangle.split.2x1")
                    }
                } else if state.comparison == .excluded {
                    Button { action(.compare) } label: { Image(systemName: "lock") }
                        .buttonStyle(PreviewToolStyle(side: side))
                        .accessibilityLabel(PreviewComparison.restrictedTitle)
                        .help(PreviewComparison.restrictedTitle)
                }
                tool(.copy, retry ? "重试复制" : "复制截图", shortcut: "C", side: side) {
                    Image(systemName: retry ? "arrow.clockwise" : "doc.on.doc")
                        .foregroundStyle(retry ? Color.yellow : Color.white)
                }
                tool(.save, "保存图片", shortcut: "S", side: side) {
                    KPActionIcon(.save, size: 15)
                }
                tool(.pin, "置顶贴图", shortcut: "P", side: side) {
                    KPActionIcon(.pin, size: 15)
                }
                if compact { closeButton(side: side) }
            }
            .modifier(PreviewPlate())
            .padding(.bottom, compact ? 0 : 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .center : .bottom)
        }
        .font(.system(size: 14, weight: .medium))
        .padding(margin)
    }

    private func closeButton(side: CGFloat = 32) -> some View {
        Button(action: dismiss) {
            Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
        }
        .buttonStyle(PreviewToolStyle(side: side))
        .accessibilityLabel(state.stackCount > 1 ? "关闭预览，按住 ⇧ 关闭此叠，按住 ⌥ 关闭全部" : "关闭预览，按住 ⌥ 点击可关闭全部")
        .help(state.stackCount > 1 ? "关闭预览 (⌘W) · ⇧ 点按关闭此叠 · ⌥ 点按关闭全部" : "关闭预览，按住 ⌥ 点击可关闭全部 (⌘W)")
    }

    private func tool<Symbol: View>(_ command: PreviewAction, _ name: String, shortcut: String, side: CGFloat = 34,
                                    @ViewBuilder symbol: () -> Symbol) -> some View {
        Button(action: { action(command) }, label: symbol)
            .buttonStyle(PreviewToolStyle(side: side, highlighted: highlight?.action == command,
                                          pressed: highlight?.action == command && highlight?.pressed == true))
            .accessibilityLabel(Text(name))
            .help("\(name) (⌘\(shortcut))")
    }
}

/// The play glyph and the entire image share a single hit target. Hover
/// reveals only the independent actions on the right, never over this button.
private struct PlayingCard: View {
    @ObservedObject var playback: RecordingPlayback
    let image: NSImage
    let label: String
    let hover: Bool
    let toggle: () -> Void

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            RecordingPlaybackView(playback: playback, poster: image)
            Button(action: toggle) {
                Color.clear
                    .overlay(alignment: .bottomLeading) {
                        if hover || !playback.playing {
                            PlaybackBadge(label: label, playing: playback.playing, compact: hover)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text((playback.playing ? "暂停播放 " : "播放 ") + label))
        }
    }
}

private struct PlaybackBadge: View {
    let label: String
    let playing: Bool
    let compact: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 10)
            ViewThatFits(in: .horizontal) {
                Text(label.replacingOccurrences(of: "  ", with: " ")).fixedSize()
                Text(label.components(separatedBy: "  ").last ?? label).fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .font(.system(size: compact ? 10 : 11, weight: .semibold)).monospacedDigit()
        .padding(.horizontal, 4)
        .frame(maxWidth: compact ? 81 : 99, minHeight: 34, maxHeight: 34)
        .modifier(PreviewPlate())
        // Keep a clear 6 pt gutter beside the file actions even on narrow panels.
        .padding(.trailing, compact ? 121 : 8)
        .padding(.leading, 8).padding(.bottom, 11)
        .allowsHitTesting(false)
    }
}

/// Keep controls legible even over white screenshots and moving video. Only
/// the small control plates use glass, never the pixels in the preview itself.
private struct PreviewPlate: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let fill = Color(red: 0.12, green: 0.15, blue: 0.20)
        let solid = opaque || contrast == .increased
        content.foregroundStyle(.white)
            .background {
                ZStack {
                    if !solid, #available(macOS 26, *) {
                        Color.clear.glassEffect(.regular, in: Capsule())
                            .environment(\.colorScheme, .dark)
                    }
                    Capsule().fill(fill.opacity(solid ? 1 : 0.89))
                }
                .clipShape(Capsule())
                .allowsHitTesting(false)
            }
            .overlay(Capsule().strokeBorder(.white.opacity(contrast == .increased ? 0.85 : 0.24),
                                             lineWidth: contrast == .increased ? 1.5 : 0.7)
                .allowsHitTesting(false))
    }
}

private struct PreviewToolStyle: ButtonStyle {
    var side: CGFloat = 34
    var highlighted = false
    var pressed = false
    @ViewState private var inside = false
    func makeBody(configuration: Configuration) -> some View {
        let opacity = (configuration.isPressed || pressed) ? 0.32 : (inside || highlighted) ? 0.19 : 0
        configuration.label
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .background(Circle().inset(by: 2).fill(.white.opacity(opacity)).allowsHitTesting(false))
            .onHover { inside = $0 }
    }
}

private struct PinAnchor {
    let point: CGPoint
    let menu: Bool
}

@MainActor
private final class PinnedImage {
    let record: UUID?
    let panel: FloatingImagePanel
    private(set) var image: NSImage
    private var onCollapse: (() -> Void)?
    private(set) var flight: AssistantPinFlight?
    var isPresented: Bool { panel.isVisible || flight?.restoring == true }
    var presentedWindowNumber: Int { flight?.windowNumber ?? panel.windowNumber }
    private var zoom: CGFloat
    private let state = PinFocus()

    init(image: NSImage, record: UUID?, visible: CGRect, offset: CGFloat) {
        self.image = image
        self.record = record
        zoom = min(1, 0.36 * visible.width / max(1, image.size.width),
                   0.45 * visible.height / max(1, image.size.height))
        let frame = CGRect(x: visible.midX + offset - 60, y: visible.midY - offset - 22, width: 120, height: 44)
        panel = FloatingImagePanel(frame: frame)
        resize(zoom, in: visible)
    }

    func show(collapse: @escaping () -> Void, close: @escaping () -> Void) {
        onCollapse = collapse
        panel.dismiss = close
        panel.command = { [weak self] key in
            switch key {
            case "=", "+": self?.scale(by: 1.2)
            case "-": self?.scale(by: 1 / 1.2)
            case "0": self?.scale(by: 0)
            default: return false
            }
            return true
        }
        installImage()
        panel.orderFrontRegardless()
    }

    func collapse(toward anchor: PinAnchor?) {
        let animation = nextFlight(anchor, restoring: false)
        panel.orderOut(nil)
        stopFlight()
        state.inside = false
        if let animation { start(animation) }
    }

    private func nextFlight(_ anchor: PinAnchor?, restoring: Bool) -> AssistantPinFlight? {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
        let target = flight.map { PinAnchor(point: $0.destination, menu: $0.targetsMenu) } ?? anchor
        guard let target else { return nil }
        // Before the first frame, the opposite command only needs to cancel.
        if let progress = flight?.progress, restoring ? progress <= 0.01 : progress >= 0.99 { return nil }
        return AssistantPinFlight(image: image, from: panel.frame, to: target.point, restoring: restoring,
                                  menu: target.menu, initialProgress: flight?.progress)
    }

    private func start(_ animation: AssistantPinFlight) {
        flight = animation
        animation.start { [weak self, weak animation] in
            guard let self, let animation, flight === animation else { return }
            finishFlight()
        }
    }

    private func finishFlight() {
        guard let finished = flight else { return }
        flight = nil
        if finished.restoring {
            state.inside = panel.frame.contains(NSEvent.mouseLocation)
            panel.ignoresMouseEvents = false
            panel.alphaValue = 1
        }
    }

    func stopFlight() {
        flight?.cancel()
        finishFlight()
    }

    func hideControls(_ hidden: Bool) {
        state.capturing = hidden
    }

    func restore(_ position: AssistantPinPosition, in visible: CGRect?, from anchor: PinAnchor?) {
        let frame = visible.map(position.restored) ?? position.frame
        zoom *= min(frame.width / max(1, position.frame.width), frame.height / max(1, position.frame.height))
        panel.setFrame(frame, display: false)
        let animation = nextFlight(anchor, restoring: true)
        stopFlight()
        state.inside = frame.contains(NSEvent.mouseLocation)
        // Reserve the pin's original stacking order now. Only the transient
        // image is visible during travel, regardless of batch completion order.
        if animation != nil {
            panel.ignoresMouseEvents = true
            panel.alphaValue = 0
        }
        panel.orderFrontRegardless()
        if let animation { start(animation) }
    }

    func dispose() {
        stopFlight()
        panel.dispose()
    }

    func replace(_ replacement: NSImage) {
        stopFlight()
        // Recreate the host so the former image isn't retained by a SwiftUI transition.
        panel.contentView = nil
        image = replacement
        scale(by: 1)
        installImage()
    }

    private func installImage() {
        let content = PinView(image: image, focus: state,
                              scale: { [weak self] factor in self?.scale(by: factor) },
                              collapse: { [weak self] in self?.onCollapse?() },
                              close: { [weak self] in self?.panel.dismiss?() })
        let host = FloatingHost(rootView: content)
        host.sizingOptions = []
        host.trackPreview { [weak state] inside in state?.inside = inside }
        panel.contentView = host
        state.inside = panel.frame.contains(NSEvent.mouseLocation)
    }

    private func scale(by factor: CGFloat) {
        guard let visible = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        resize(factor == 0 ? 1 : zoom * factor, in: visible)
    }

    private func resize(_ requested: CGFloat, in visible: CGRect) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let maximum = min(visible.width / size.width, visible.height / size.height)
        let minimum = min(1, 120 / max(size.width, size.height))
        zoom = min(maximum, max(minimum, requested))
        let width = max(120, (size.width * zoom).rounded())
        let height = max(44, (size.height * zoom).rounded())
        let x = min(visible.maxX - width, max(visible.minX, panel.frame.midX - width / 2))
        let y = min(visible.maxY - height, max(visible.minY, panel.frame.midY - height / 2))
        panel.setFrame(CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height), display: true)
    }
}

private final class PinFocus: ObservableObject {
    @Published var inside = false
    @Published var capturing = false
}

private struct PinView: View {
    let image: NSImage
    @ObservedObject var focus: PinFocus
    let scale: (CGFloat) -> Void
    let collapse: () -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(KP.canvas)
                .accessibilityLabel("桌面贴图")
                .accessibilityAction(named: "缩小") { scale(1 / 1.2) }
                .accessibilityAction(named: "放大") { scale(1.2) }
                .accessibilityAction(named: "收起贴图", collapse)
                .accessibilityAction(named: "关闭贴图", close)
            PinGestureSurface(scale: scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !focus.capturing {
                ViewThatFits(in: .horizontal) {
                    controls(side: 32, labeled: true)
                    controls(side: 26, labeled: false)
                }
                .padding(6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(KP.line).allowsHitTesting(false))
        .animation(reducedMotion ? nil : .easeOut(duration: 0.1), value: focus.inside)
    }

    // Keep the same action under the pointer as the other tools appear.
    // On the smallest pin four 26 pt targets plus the gap and padding fit exactly.
    private func controls(side: CGFloat, labeled: Bool) -> some View {
        HStack(spacing: 4) {
            if focus.inside {
                HStack(spacing: 0) {
                    control("minus", "缩小") { scale(1 / 1.2) }
                    control("plus", "放大") { scale(1.2) }
                    control("xmark", "关闭贴图", action: close)
                }
                .buttonStyle(PreviewToolStyle(side: side))
                .modifier(PreviewPlate())
                .transition(.opacity)
            }
            Button(action: collapse) {
                HStack(spacing: 0) {
                    if focus.inside && labeled {
                        Text("收起").font(.system(size: 12, weight: .medium))
                            .fixedSize().padding(.leading, 11)
                    }
                    Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold))
                        .frame(width: focus.inside ? side : 26, height: focus.inside ? side : 26)
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .modifier(PreviewPlate())
            .opacity(focus.inside ? 1 : 0.78)
            .accessibilityLabel("收起贴图").help("收起贴图")
        }.fixedSize()
    }

    private func control(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium))
        }
        .accessibilityLabel(title).help(title)
    }
}

private struct PinGestureSurface: NSViewRepresentable {
    let scale: (CGFloat) -> Void
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ nsView: DragView, context: Context) { nsView.scale = scale }

    final class DragView: NSView {
        var scale: ((CGFloat) -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { scale?(0) }
            else { window?.performDrag(with: event) }
        }
        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty else { return }
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 0.005 : 0.08
            scale?(1 + min(0.25, max(-0.25, event.scrollingDeltaY * multiplier)))
        }
        override func magnify(with event: NSEvent) { scale?(max(0.1, 1 + event.magnification)) }
    }
}
