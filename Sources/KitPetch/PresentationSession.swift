import AppKit
import Combine

/// Temporary drawing surfaces only. No CaptureProgress, picker, recorder or export.
@MainActor
final class PresentationSession {
    let id = UUID()
    let hud: RecordingHUD
    private let keys: HotKeys
    private var observers = Set<AnyCancellable>()
    private(set) var closed = false
    private(set) var escapeRegistered = false

    init(screen: NSScreen, keys: HotKeys, excluded: @escaping () -> Set<String> = { [] },
         onExit: @escaping (_ displayChanged: Bool) -> Void) {
        self.keys = keys
        hud = RecordingHUD(screen: screen, selection: screen.frame, strip: nil, placement: .menu,
                           pixels: PresentationPixels(screen: screen, excluded: excluded))
        hud.controls.onEndPresentation = { onExit(false) }
        // Carbon also receives Escape while the pointer passes through to another app.
        // Local events cover our own text fields without observing global key input.
        escapeRegistered = keys.setScreenTextCancel { onExit(false) }
        let workspace = NSWorkspace.shared.notificationCenter
        let names = [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.willSleepNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
        let screenChange = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
        Publishers.MergeMany([screenChange] + names.map { workspace.publisher(for: $0) })
            .sink { [weak self] _ in
                guard self?.closed == false else { return }
                onExit(true)
            }.store(in: &observers)
    }

    func reveal() { hud.reveal() }

    func close() {
        guard !closed else { return }
        closed = true
        observers.removeAll()
        keys.setScreenTextCancel(nil)
        hud.controls.onEndPresentation = nil
        hud.close()
    }
}

extension AppController {
    func startPresentation() {
        if let session = presentationSession { session.reveal(); return }
        guard !isCapturing, advancedCapture == nil, !screenText.active, let screen else { return }
        let safe = RecordingLayout(display: ShelfGeometry(screen), visible: screen.visibleFrame,
                                   selection: screen.frame).safe
        guard safe.width >= RecordingControls.presentationToolsSize.width,
              safe.height >= RecordingControls.mainSize(menu: false).height + 17
                            + RecordingControls.toolsSize.height + RecordingControls.detailsSize.height else {
            toast(RecordingStrings.text("presentationSmall"), warning: true)
            return
        }
        closeHistory(animated: false)
        toastPanel?.orderOut(nil)
        let session = PresentationSession(screen: screen, keys: keys, excluded: { [weak self] in self?.prefs.excluded ?? [] }) { [weak self] changed in
            self?.stopPresentation()
            if changed { self?.toast(RecordingStrings.text("presentationInterrupted")) }
        }
        presentationSession = session
        if !session.escapeRegistered { toast(RecordingStrings.text("presentationEscape"), warning: true) }
    }

    func stopPresentation() {
        let previous = presentationSession
        presentationSession = nil
        previous?.close()
    }
}
