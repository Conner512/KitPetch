import SwiftUI

enum SettingsStyle {
    static let defaultSize = CGSize(width: 736, height: 620)
    static let minimumSize = CGSize(width: 644, height: 416)
    static let section = Font.system(size: 14, weight: .semibold)
    static let body = Font.system(size: 15)
    static let note = Font.system(size: 13)
    static let rowHeight: CGFloat = 56
    static let detailHeight: CGFloat = 58
    static let groupSpacing: CGFloat = 18
    static let pickerWidth: CGFloat = 128
}

extension SettingsSection {
    private var keywords: String {
        switch self {
        case .general: "屏幕取字 OCR 开机 启动 登录 自动运行 外观 跟随系统 颜色 深色 浅色 主题 快速开始 截图工具栏 All-in-One"
        case .menuBar: "菜单栏 菜单项 分组 拖动 排序 显示 隐藏 自定义 恢复默认布局 贴图 收起全部贴图 恢复全部贴图 滚动截图 恢复预览 区域录制 窗口录制 全屏录制 演示模式 Menu Bar Presentation"
        case .island: "主屏顶部 屏幕顶部 屏幕上方 刘海 顶部居中 文件清单 暂存文件 复制文件名 拖放 音乐控制 播放来源 系统播放 正在播放 当前播放 仅 Apple Music 暂停 切歌 随机播放 声音输出 设备 曲目 封面 自动化 音乐授权 权限 切换 截图和录制时隐藏灵动岛 截图时隐藏 录屏时隐藏 GIF Dynamic Island Now Playing"
        case .screenshot: "拍摄选项 拍摄时显示桌面图标 隐藏桌面图标 桌面文件夹 截图对照 截图保存规则 跟随系统 自定义 对照保留时间 画面对照 对照缓存 相似截图 窗口截图 窗口背景 桌面壁纸 渐变 自选图片 透明背景 留白 边距 阴影 Shift 拷贝 自动复制截图 显示悬浮预览 出现位置 停留时间 保存与格式 自动保存截图 保存位置 保存目录 图片格式 视频格式 PNG JPG JPEG HEIC TIFF GIF 滚动截图 长截图 自动滚动 手动滚动 录屏 屏幕录制 录屏控件显示方式 系统自动判定 固定显示 菜单栏显示 批注 画笔 聚光灯 马赛克 视频 暂停录制 继续录制 剪辑 修剪 MP4 MOV 悬浮 浮动 预览 缩略图 浮窗 堆叠 关闭全部 角落 时间 停留"
        case .clipboard: "图片取字 自动识别 文字 OCR 收藏 模板 记录与粘贴 记录剪贴板历史 粘贴方式 本机存储 清空历史记录 文件 文件夹 文件路径 视频 分类 历史记录 自动记录 暂停 存储 容量 存储上限 手动 MB GB 占用 保留时间 天数 清理 清空 纯文本 粘贴 黏贴 复制 目标"
        case .assistant: "显示助手 圆点颜色 圆点外观 颜色模式 跟随系统 浅色 深色 整体比例 缩放 大小 放大 缩小 桌面助手 悬浮球 小圆点 扇形菜单 贴边 贴图 收起全部贴图 恢复全部贴图 收起贴图 恢复贴图 PIN 百分比 更多 首页 下一层 子菜单 自定义 添加功能 编辑下一层 上次使用的层级 回到首页"
        case .hotkeys: "演示模式 批注 Presentation 贴图 PIN 收起全部贴图 恢复全部贴图 收起贴图 恢复贴图 恢复预览 屏幕取字 OCR 快捷方式 组合键 截图工具栏 All-in-One 按键 键盘 热键 区域 截图 截屏 全屏 窗口 纯文本 粘贴 剪贴板"
        case .privacy: "访问 排除应用 黑名单 密码 敏感 过滤 忽略 授权 录屏 屏幕录制 辅助功能 设备控制 数据访问"
        case .updates: "版本 关于 升级 手动替换 应用位置 在线更新 检查更新 自动检查更新 频次 检查时间 每天 每周 间隔 下载 GitHub 测试版 Beta版 更新通道 main 分支"
        }
    }

    static func results(for text: String) -> [Self] {
        let terms = text.split(whereSeparator: \.isWhitespace)
        var matches = allCases.filter { tab in
            let index = [tab.title, tab.subtitle, tab.keywords].joined(separator: " ")
            return terms.allSatisfy { index.localizedStandardContains(String($0)) }
        }
        // Return opens the first result. Prefer the named pane over a keyword
        // such as “菜单栏显示” in recording settings.
        let name = terms.joined(separator: " ")
        if let index = matches.firstIndex(where: { $0.title == name || $0.rawValue == name }) {
            matches.insert(matches.remove(at: index), at: 0)
        }
        return matches
    }
}

struct SettingsGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(SettingsStyle.section).foregroundStyle(KP.muted)
                .padding(.leading, 4).accessibilityAddTraits(.isHeader)
            KPGroup { content }
        }
    }
}

extension View {
    /// On macOS 26 the default picker hugs its selection, even with an external frame.
    @ViewBuilder
    func settingsPicker(width: CGFloat = SettingsStyle.pickerWidth) -> some View {
        if #available(macOS 26, *) {
            self.labelsHidden().buttonSizing(.flexible).frame(width: width, alignment: .trailing)
        } else {
            self.labelsHidden().frame(width: width, alignment: .trailing)
        }
    }
}

struct KPSettingsSearch: View {
    @Binding var text: String
    let placeholder: String
    var submit: () -> Void = {}
    @FocusState private var focused: Bool
    var body: some View {
        let shape = Capsule()
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(KP.muted)
            TextField(placeholder, text: $text).textFieldStyle(.plain).font(.system(size: 14))
                .focused($focused).onSubmit(submit)
                .onExitCommand {
                    if text.isEmpty { focused = false } else { text = "" }
                }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(KP.muted)
                }.buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 11).frame(height: 33)
        .background(Color.primary.opacity(0.06), in: shape)
        .overlay(shape.strokeBorder(focused ? KP.accent : Color.clear, lineWidth: focused ? 1.6 : 0.9))
        .contentShape(shape).onTapGesture { focused = true }
    }
}
