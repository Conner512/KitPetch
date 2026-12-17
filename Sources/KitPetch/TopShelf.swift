import SwiftUI
import AppKit
import Combine
import QuartzCore

@MainActor final class ShelfState: ObservableObject {
    @Published var page = ShelfPage.folded
    let audio = ShelfAudioControls()
    private static let pageKey = "islandLastPage"
    private let defaults: UserDefaults?
    @Published private var lastPage: ShelfPage

    // Illustrations and test fixtures don't read or write user preferences.
    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        let saved = defaults?.string(forKey: Self.pageKey)
        lastPage = saved == ShelfPage.files.rawValue ? .files : .music
    }

    func remember(_ page: ShelfPage) {
        guard (page == .music && musicEnabled) || (page == .files && filesEnabled),
              page != lastPage else { return }
        lastPage = page
        defaults?.set(page.rawValue, forKey: Self.pageKey)
    }

    @Published var dropping = false
    @Published var filesEnabled = true
    @Published var musicEnabled = true
    @Published var geometry = ShelfGeometry(screen: CGRect(x: 0, y: 0, width: 1440, height: 900))
    @Published var source: PlaybackSource = .system
    private struct NowPlaying {
        let item: PlaybackItem
        let cover: NSImage?
        let icon: NSImage?
        var tint: Color = .white.opacity(0.72)
    }
    @Published private var playback = NowPlaying(item: .idle, cover: nil, icon: nil)
    var cover: NSImage? { playback.cover }
    var waveTint: Color { playback.tint }
    var playerIcon: NSImage? { playback.icon }
    var item: PlaybackItem { playback.item }
    func display(_ item: PlaybackItem) {
        let data = item.track?.artwork
        let cover = data == track?.artwork ? playback.cover : data.flatMap { NSImage(data: $0) }
        var icon: NSImage?
        if cover == nil, source == .system, let app = item.app, app.pid > 0, app.bundleID != "com.apple.Music" {
            if app == playback.item.app, let cached = playback.icon { icon = cached }
            else if let running = NSRunningApplication(processIdentifier: app.pid),
                    running.bundleIdentifier == app.bundleID { icon = running.icon }
        }
        let tint = cover === playback.cover ? playback.tint : Self.tint(for: cover)
        playback = NowPlaying(item: item, cover: cover, icon: icon, tint: tint)
    }

    // Sample only when the cover changes, never from the waveform timer.
    private static func tint(for cover: NSImage?) -> Color {
        guard let image = cover?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { return .white.opacity(0.72) }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let color = rep.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB) else { return .white.opacity(0.72) }
        return Color(hue: color.hueComponent, saturation: min(0.85, color.saturationComponent * 1.25),
                     brightness: max(0.68, color.brightnessComponent))
    }
    var track: AppleMusicTrack? {
        get { item.track }
        set { display(.music(newValue)) }
    }
    let tray = TrayStore()
    @Published var presentation: ShelfPose?
    var showsSwitch: Bool { filesEnabled && musicEnabled }
    var preferredPage: ShelfPage {
        if filesEnabled && (dropping || !musicEnabled || lastPage == .files) { return .files }
        return musicEnabled ? .music : .folded
    }
    var size: CGSize { target(page).size }

    func target(_ page: ShelfPage, hovering: Bool = false) -> ShelfPose {
        geometry.pose(page, playing: musicEnabled && track != nil,
                      count: filesEnabled ? tray.files.count : 0, hovering: hovering)
    }
}

private final class ShelfHostingView: NSHostingView<TopShelfView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class ShelfPanel: NSPanel {
    var openIfFolded: (() -> Bool)?
    private var consumedPress = false

    func setPassive(_ passive: Bool, filesEnabled: Bool) {
        // Keep the folded island above the menu bar, below capture controls.
        level = passive ? .statusBar : .init(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        ignoresMouseEvents = passive
        acceptsMouseMovedEvents = !passive
        if filesEnabled && !passive { contentView?.registerForDraggedTypes([.fileURL]) }
        else { contentView?.unregisterDraggedTypes() }
    }

    // Handle the entire folded panel, including a partially closed one, so
    // its release can never reach the newly revealed transport controls.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            consumedPress = openIfFolded?() == true
            if consumedPress { return }
        } else if consumedPress && event.type == .leftMouseUp {
            consumedPress = false
            return
        } else if consumedPress && event.type == .leftMouseDragged { return }
        super.sendEvent(event)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The same view owns the drag destination while the panel expands, even
/// when the now-playing card was visible when the drag began.
private final class ShelfSurface: NSView {
    weak var owner: TopShelfController?
    private var tracking: NSTrackingArea?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }
    override func mouseEntered(with event: NSEvent) { owner?.entered() }
    override func mouseExited(with event: NSEvent) { owner?.exited() }

    private func accepts(_ sender: NSDraggingInfo) -> Bool {
        guard let owner, owner.captureMode == .normal else { return false }
        let state = owner.state
        return state.filesEnabled && !state.tray.isDraggingOut && (sender.draggingSource as? TrayStore) !== state.tray
            && sender.draggingSourceOperationMask.contains(.copy)
            && sender.draggingPasteboard.availableType(from: [.fileURL]) != nil
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender) else { return [] }
        owner?.beginDrop()
        return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender) else { return [] }
        if owner?.state.dropping == false { owner?.beginDrop() }
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { owner?.endDrop() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { accepts(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { owner?.endDrop() }
        guard accepts(sender), let owner else { return false }
        let ok = owner.state.tray.accept(sender.draggingPasteboard)
        if ok { owner.state.remember(.files) }
        else { owner.onError?("请拖入已保存在本机且可访问的文件。") }
        return ok
    }
    override func draggingEnded(_ sender: NSDraggingInfo) { owner?.endDrop() }
}

@MainActor final class TopShelfController {
    let state: ShelfState
    private var outputMenu: NSMenu?

    init(defaults: UserDefaults? = nil) {
        state = ShelfState(defaults: defaults)
        state.audio.onError = { [weak self] in self?.onError?($0) }
    }

    func refreshAfterMusicAuthorization() {
        music.refreshAfterMusicAuthorization()
        if state.page == .music { state.audio.update(state.item) }
    }

    var onError: ((String) -> Void)?
    var onCopy: ((String) -> Void)?
    private let music = ShelfPlayback()
    private var panel: ShelfPanel?
    enum CaptureMode { case normal, passive, hidden }
    private(set) var captureMode = CaptureMode.normal
    private var delayed: DispatchWorkItem?
    private var hovering = false
    private var flight: (motion: ShelfMotion, began: CFTimeInterval, link: CADisplayLink)?
    private var observers = Set<AnyCancellable>()
    private var outside: Any?
    private var local: Any?

    func configure(files: Bool, music enabled: Bool, source: PlaybackSource = .system) {
        state.filesEnabled = files
        state.musicEnabled = enabled
        state.source = source
        guard files || enabled else { stop(); return }
        if observers.isEmpty {
            music.onError = { [weak self] in self?.onError?($0) }
            music.$item.removeDuplicates().sink { [weak self] item in
                guard let self else { return }
                self.state.display(item)
                if self.state.page == .music { self.state.audio.update(item) }
                self.resizeFolded()
            }.store(in: &observers)
            state.tray.$files.map(\.count).removeDuplicates().receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.resizeFolded() }.store(in: &observers)
            state.tray.$isDraggingOut.dropFirst().receive(on: RunLoop.main).sink { [weak self] dragging in
                if !dragging { self?.exited() }
            }.store(in: &observers)
        }
        if enabled { music.start(source) } else { music.stop() }
        reposition()
    }

    func reposition() {
        hide()
        guard captureMode != .hidden, !observers.isEmpty, let display = NSScreen.screens.first else { return }
        state.geometry = ShelfGeometry(display)
        state.presentation = state.target(.folded)
        let frame = state.geometry.frame(state.size)
        let window = ShelfPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        window.openIfFolded = { [weak self] in
            guard let self, captureMode == .normal, state.page == .folded,
                  !state.dropping, !state.tray.isDraggingOut else { return false }
            show(state.preferredPage)
            return true
        }
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.isExcludedFromWindowsMenu = true
        window.animationBehavior = .none
        let surface = ShelfSurface(frame: .init(origin: .zero, size: frame.size))
        surface.owner = self
        let view = TopShelfView(state: state, tray: state.tray,
            show: { [weak self] in self?.show($0, explicit: true) },
            command: { [weak self] in self?.music.send($0) },
            copy: { [weak self] in self?.onCopy?($0) },
            chooseOutput: { [weak self] in self?.showOutputMenu() })
        let host = ShelfHostingView(rootView: view)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = CGRect(origin: .zero, size: state.size)
        surface.addSubview(host)
        window.contentView = surface
        window.setPassive(captureMode == .passive, filesEnabled: state.filesEnabled)
        panel = window
        window.orderFrontRegardless()
        window.setFrame(frame, display: true)
    }

    func setCapturing(_ active: Bool, hide: Bool) {
        let mode: CaptureMode = active ? (hide ? .hidden : .passive) : .normal
        guard mode != captureMode else { return }
        captureMode = mode
        if mode == .hidden { self.hide(); return }
        guard let panel else { reposition(); return }
        // Collapse immediately, before a picker or recording filter can take
        // its first snapshot. Keep the same window ID for the entire capture.
        if mode == .passive {
            resetInteraction()
            apply(state.target(.folded))
        }
        panel.setPassive(mode == .passive, filesEnabled: state.filesEnabled)
    }

    func stop() {
        hide()
        observers.removeAll()
        music.stop()
        state.display(.idle)
    }

    private func resetInteraction() {
        delayed?.cancel()
        stopMotion()
        outputMenu?.cancelTracking()
        state.audio.update(nil)
        hovering = false
        music.endProgressUpdates()
        removeOutsideMonitor()
        state.page = .folded
        state.dropping = false
    }

    private func hide() {
        resetInteraction()
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        state.presentation = nil
    }

    private func resizeFolded() {
        guard state.page == .folded else { return }
        move(to: state.target(.folded, hovering: hovering))
    }

    func openFromMenu() { show(state.filesEnabled ? .files : .music, explicit: true) }

    func entered() {
        delayed?.cancel()
        guard captureMode == .normal, state.page == .folded, !hovering, !state.tray.isDraggingOut,
              NSEvent.pressedMouseButtons == 0 else { return }
        hovering = true
        resizeFolded()
    }

    func exited() {
        delayed?.cancel()
        guard captureMode == .normal, !state.dropping, !state.tray.isDraggingOut, outputMenu == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, let panel, outputMenu == nil, !panel.frame.contains(NSEvent.mouseLocation),
                  !state.dropping, !state.tray.isDraggingOut else { return }
            hovering = false
            if state.page == .folded { resizeFolded() }
            else { show(.folded) }
        }
        delayed = item
        // Allow the pointer to cross a rounding boundary during a resize.
        DispatchQueue.main.asyncAfter(deadline: .now() + (state.page == .folded ? 0.02 : 0.085), execute: item)
    }

    func beginDrop() {
        guard captureMode == .normal, state.filesEnabled, !state.tray.isDraggingOut else { return }
        state.dropping = true
        show(.files)
    }

    func endDrop() {
        guard state.dropping else { return }
        state.dropping = false
        exited()
    }

    private func show(_ page: ShelfPage, explicit: Bool = false) {
        guard panel != nil, captureMode == .normal, !state.dropping || page == .files,
              page != .files || state.filesEnabled, page != .music || state.musicEnabled else { return }
        delayed?.cancel()
        if page == .music {
            // Opening the last page is passive. Only tapping the metadata
            // itself requests a manual resync.
            music.refresh(userInitiated: explicit && state.page == .music)
        } else { music.endProgressUpdates() }
        hovering = false
        if !state.dropping { state.remember(page) }
        state.page = page
        state.audio.update(page == .music ? state.item : nil)
        move(to: state.target(page))
        if page == .folded { removeOutsideMonitor() } else { installOutsideMonitor() }
    }

    private func move(to target: ShelfPose) {
        guard let panel, let current = state.presentation, flight?.motion.to != target else { return }
        stopMotion()
        let motion = ShelfMotion(from: current, to: target, geometry: state.geometry,
                                 reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard motion.duration > 0 else { apply(target); return }
        let link = panel.screen?.displayLink(target: self, selector: #selector(tick(_:)))
            ?? panel.displayLink(target: self, selector: #selector(tick(_:)))
        flight = (motion, CACurrentMediaTime(), link)
        link.add(to: .main, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + motion.duration + 0.08) { [weak self, weak link] in
            guard let self, let link, flight?.link === link else { return }
            stopMotion()
            apply(target)
        }
    }

    private func stopMotion() {
        flight?.link.invalidate()
        flight = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let flight, flight.link === link else { return }
        let elapsed = link.targetTimestamp - flight.began
        if elapsed >= flight.motion.duration { stopMotion() }
        apply(flight.motion.sample(elapsed))
    }

    private func apply(_ pose: ShelfPose) {
        guard let panel else { return }
        // Use integral window extents. The shape animates at subpixel
        // precision within them, without a full-size invisible hit target.
        // On a Retina display the measured notch can be an odd or
        // fractional number of points. Restore the exact original hit area.
        let size = flight == nil ? pose.size :
            CGSize(width: ceil(pose.size.width / 2) * 2, height: ceil(pose.size.height))
        let frame = state.geometry.frame(size)
        state.presentation = pose
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        let shadow = pose.elevation > 0.12
        if panel.hasShadow != shadow { panel.hasShadow = shadow }
        if shadow { panel.invalidateShadow() }
    }

    // Use a native menu and keep the panel alive while the pointer travels
    // from the speaker button into a separate menu window.
    private func showOutputMenu() {
        guard let panel, state.page == .music, outputMenu == nil else { return }
        delayed?.cancel()
        let audio = state.audio
        audio.refreshOutputs()
        let menu = NSMenu(title: "声音输出")
        menu.addItem(withTitle: audio.outputs.isEmpty ? "暂无可用输出设备" : "系统声音输出",
                     action: nil, keyEquivalent: "")
        for device in audio.outputs {
            let item = menu.addItem(withTitle: device.name, action: #selector(selectOutput(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: device.symbol, accessibilityDescription: nil)
            item.state = device.isDefault ? .on : .off
            item.representedObject = device
        }
        outputMenu = menu
        menu.popUp(positioning: nil, at: CGPoint(x: panel.frame.maxX - 84, y: panel.frame.minY + 16), in: nil)
        outputMenu = nil
        exited()
    }

    @objc private func selectOutput(_ sender: NSMenuItem) {
        guard let device = sender.representedObject as? ShelfAudioOutput else { return }
        state.audio.select(device)
    }

    private func installOutsideMonitor() {
        guard outside == nil, local == nil else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        outside = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            if self?.outputMenu == nil { self?.show(.folded) }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            if let self, self.outputMenu == nil, event.window !== self.panel { self.show(.folded) }
            return event
        }
    }

    private func removeOutsideMonitor() {
        if let outside { NSEvent.removeMonitor(outside) }
        if let local { NSEvent.removeMonitor(local) }
        outside = nil
        local = nil
    }
}
