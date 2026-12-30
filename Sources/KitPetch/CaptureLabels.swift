import Foundation

/// Resource lookup also accepts an explicit language so the same native
/// controls can be exercised in both languages without changing system settings.
struct CaptureLabels {
    var language: String? = nil

    func callAsFunction(_ key: String) -> String {
        RecordingStrings.text(key, table: "Capture", language: language)
    }

    func title(_ tool: CaptureTool) -> String {
        if tool == .video { return self("recordScreen") }
        return RecordingStrings.text(tool.rawValue, table: "Menu", language: language)
    }

    func tip(_ tool: CaptureTool, number: Int) -> String {
        let action = tool == .video ? title(tool) + " · " + self("chooseFirst") : title(tool)
        return action + "  ·  " + String(number)
    }
}
