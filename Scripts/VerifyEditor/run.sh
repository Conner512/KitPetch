#!/bin/bash
# Exercise the actual submit and save paths with private fixtures. Keep
# generated Swift files and the compiled harness out of the source tree.
set -eu
cd "$(dirname "$0")/../.."
mkdir -p .build/qa-editor
cp Scripts/VerifyEditor/QA.swift Scripts/VerifyEditor/prepare.py .build/qa-editor/
cd .build/qa-editor
python3 prepare.py
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$PWD/cache" -swift-version 5 -lsqlite3 \
    StorageInput.swift ComparisonPolicy.swift ComparisonPixels.swift ClipboardSource.swift ClipboardScreenshot.swift \
    ClipboardService.swift ClipboardServicePaste.swift EditorDocument.swift EditorHighlight.swift EditorMagnifier.swift EditorComposition.swift EditorPhoto.swift \
    WindowCaptureStyle.swift ShotBackground.swift CaptureMode.swift FileReferences.swift HistoryStore.swift ManagedRecording.swift \
    RecordingScratch.swift RecordingPlacement.swift PreviewAttachment.swift ShotRestriction.swift HistoryPause.swift \
    MenuPreferences.swift AssistantPreferences.swift RecordingStrings.swift Shortcuts.swift CaptureTools.swift \
    StillFormat.swift StillExport.swift ScrollExport.swift Preferences.swift Submit.swift QA.swift -o A05
./A05
