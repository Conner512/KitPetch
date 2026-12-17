import Foundation

/// Declaration order also determines the number keys in All-in-One.
enum CaptureTool: String, CaseIterable {
    case area, window, screen, scroll, gif, video

    var title: String {
        switch self {
        case .area: return "区域截图"
        case .window: return "窗口截图"
        case .screen: return "全屏截图"
        case .scroll: return "滚动截图"
        case .gif: return "GIF 录制"
        case .video: return "屏幕录制"
        }
    }

    var icon: String {
        switch self {
        case .area: return "viewfinder"
        case .window: return "macwindow"
        case .screen: return "display"
        case .scroll: return "arrow.up.and.down.text.horizontal"
        case .gif: return "photo.stack"
        case .video: return "record.circle"
        }
    }
}
