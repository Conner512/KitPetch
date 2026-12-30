from pathlib import Path
import hashlib
import shutil
root = Path(__file__).resolve().parent
src = root.parents[1] / "Sources/KitPetch"
for name in ["StillFormat", "StillExport", "EditorDocument", "EditorHighlight", "EditorMagnifier", "EditorComposition", "EditorPhoto",
             "WindowCaptureStyle", "ShotBackground", "FileReferences", "ManagedRecording", "HistoryStore",
             "Preferences", "MenuPreferences", "AssistantPreferences", "RecordingStrings", "CaptureTools", "ShotRestriction", "PreviewAttachment",
             "ComparisonPolicy", "ClipboardSource", "ClipboardScreenshot",
             "ClipboardService", "ClipboardServicePaste"]:
    shutil.copyfile(src / f"{name}.swift",root / f"{name}.swift")
# Keep the preference models, without the app's timers, Carbon registration or settings views.
placement = (src / "RecordingPlacement.swift").read_text()
(root / "RecordingPlacement.swift").write_text(placement[:placement.index("/// All frames")])
pause = (src / "HistoryPause.swift").read_text()
(root / "HistoryPause.swift").write_text(pause[:pause.index("extension AppController {")])
keys = (src / "HotKeys.swift").read_text()
settings = (src / "HotKeysSettings.swift").read_text()
(root / "Shortcuts.swift").write_text(keys[:keys.index("@MainActor protocol HotKeyRegistry")]
                                     + settings[settings.index("extension ShortcutAction {"):])
comparison = (src / "ComparisonService.swift").read_text()
(root / "ComparisonPixels.swift").write_text("import AppKit\nimport ImageIO\n" +
    comparison[comparison.index("enum ComparisonPixels {"):comparison.index("private enum ComparisonJob {")])
limit = (src / "StorageLimitSettings.swift").read_text()
(root / "StorageInput.swift").write_text(limit[:limit.index("struct StorageLimitButton:")])
capture = (src / "CaptureService.swift").read_text()
(root / "CaptureMode.swift").write_text(capture[capture.index("enum CaptureMode {"):capture.index("enum CaptureGeometry {")])
# ClipboardService retains the working file while a copied recording is live.
# Pull in the lease only, without the recording windows and the app delegate.
draft = (src / "RecordingDraft.swift").read_text()
(root / "RecordingScratch.swift").write_text(draft[:draft.index("struct RecordingInfo:")])
# The editor save extension also accepts a prepared scrolling capture.
scroll = (src / "ScrollCapture.swift").read_text()
start = scroll.index("struct ScrollExport {")
(root / "ScrollExport.swift").write_text("import Foundation\n" + scroll[start:scroll.index("\n}", start)+2])
images = (src / "Images.swift").read_text()
submit = images[images.index("    private func canCommitImage("):images.index("    private var fileName:")]
save = images[images.index("    private var fileName:"):images.index("private struct EditorSession")]
# Keep save() complete, substitute only the macOS modal dialog class, intercepting its URL with a temporary test path.
save = save.replace("let dialog = NSSavePanel()", "let dialog = TestDialog()")
assert save.count("let dialog = TestDialog()") == 1
(root / "Submit.swift").write_text("import AppKit\nimport UniformTypeIdentifiers\nextension AppController {\n" + submit + save)
print("AppController.submit SHA256",hashlib.sha256(submit.encode()).hexdigest())
