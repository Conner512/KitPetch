import SwiftUI

/// The menu and title bar share a single help panel, centered on Settings.
struct SettingsHelp: View {
    @ObservedObject var keys: HotKeys
    let dismiss: () -> Void
    @FocusState private var focused: Bool
    @ViewState var tips = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.20).contentShape(Rectangle()).onTapGesture(perform: dismiss)
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 12) {
                    Text("使用帮助").font(.system(size: 20, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Picker("帮助内容", selection: $tips) {
                        Text("快捷键").tag(false)
                        Text("操作提示").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 190)
                    Button(action: dismiss) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(.primary.opacity(0.07), in: Circle())
                    }.buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel("关闭帮助")
                }
                ScrollView {
                    if tips {
                        VStack(alignment: .leading, spacing: 14) {
                            tip("区域截图", "在工具栏按数字 1–5 选择工具。区域截图与录屏共用上次确认的范围。拖动调整，按住 ⌥ 拖动重新框选，按回车确认截图。")
                            tip("拍摄画面", "预览浮窗会自动隐藏。在「截图与录制」中关闭「拍摄时显示桌面图标」，截图和录屏都会过滤桌面文件和文件夹图标。")
                            tip("滚动截图", "框选后可手动或自动滚动。若提示未覆盖滚动区域，可调整范围重截。衔接暂停时，稍向上滚动再重试，或切为手动。按 Esc 取消。")
                            tip("窗口截图", "在「截图与录制」选择壁纸、渐变、自选图片或透明背景。壁纸跟随窗口截图所在屏幕，无法读取时保留原始窗口截图。按住 ⇧ 点击窗口可临时去掉背景、留白和阴影。")
                            tip("截图编辑", "打开截图时默认选中矩形，拖动即可画框。选择文字工具后，在图上输入文字，拖动文字框的边或角调整大小。细蓝框仅供编辑，开启「边框」才会导出文字边框。用「添加图片」插入新截图或本地图片，也可粘贴图片、拼接多张截图，在「背景」中开启「记住样式」，让新截图沿用边距、圆角、阴影和配色。")
                            tip("屏幕取字", "按 \(keys.label(.screenText)) 拖框取字。成功后只复制文字，按 Esc 取消。剪贴板图片下的识别文字需手动复制或粘贴。")
                            tip("灵动岛", "点按回到上次使用的功能，点右上角的托盘或音符按钮切换。拖入文件可展开托盘。截图和录制时默认保持收起，可在「灵动岛」设置中改为隐藏。")
                            tip("播放来源", "默认跟随系统当前播放。仅连接 iPhone 镜像不会显示播放卡片。系统确认播放但未提供标题时，其他播放器可显示应用名。选择「仅 Apple Music」后，只显示和控制「音乐」。点按封面或标题可重新同步。")
                            tip("音乐授权", "进入「设置 › 灵动岛」，开启播放控制。若「音乐」未运行，可点「打开音乐…」。按系统提示允许控制「音乐」后，会立即同步当前曲目和封面。")
                            tip("截图对照", "点任一截图浮窗的分屏图标，选择相似截图，或从剪贴板拖入图片。能确认时间时左新右旧。并排联动会对齐共同区域，关闭联动可查看完整截图。「差异」用橙色标出共同区域的变化，高亮不会导出。「复制对照图」和「导出对照图」都保留完整画面和标注。敏感内容请用实色遮挡。")
                            tip("文字收藏", "在剪贴板中收藏并命名常用文字。打开收藏后按名称或内容搜索，清空普通历史时保留收藏。")
                            tip("预览与标注", "移入浮窗可编辑、保存或贴图。点张数或左右箭头切换预览，按住 ⇧ 点关闭可关闭此叠，按住 ⌥ 点关闭可关闭全部。编辑时按 ⌘1 查看实际像素，点虚化的浮窗回到编辑器。")
                            tip("桌面贴图", "点贴图右上角的收起按钮，将它收进助手或菜单栏图标。点助手旁的缩略图可单张恢复。菜单栏和助手都能批量收起或恢复，也可以在「快捷键」中为它们指定组合键。")
                            tip("恢复预览", "在菜单栏选择「恢复预览」，按最近 5、10、20 项或今天、近 3 天、近 7 天查看。点击恢复单项，按 1–5 快速恢复，点「多选」可跨日期勾选最多五项，按回车恢复。")
                            tip("录屏控件", "自动模式优先将控件放在选区外。全屏或空间不足时，点屏幕顶部的录制计时器展开。鼠标离开控件 5 秒后收起。可在「截图与录制」更改显示方式。")
                            tip("录制时批注", "点「批注」选择画笔或形状，点「更多」使用聚光灯、文字、马赛克等工具。计时器设置新笔迹的保留时间。点指针恢复操作，已录入的批注画面会保留。")
                            tip("录制与剪辑", "在「屏幕录制」中先选 GIF、MP4 或 MOV，再开始录制。点预览播放或暂停，点铅笔编辑。用「裁画面」调整画面和尺寸，按 I 和 O 设定起点与终点。剪贴板支持原地播放本机 MP4、MOV 和 GIF，拖进度条可定位。GIF 同时列入「文件」和「视频」。")
                            tip("二维码", "截图浮窗出现二维码图标时，点图标放大，再点图中的码查看内容。核对网址后才选择是否打开。")
                            tip("添加附件", "从预览浮窗拖动截图或录制到邮件等支持文件的输入区。编辑完成后可拖出修改过的版本。")
                            tip("检查更新", "菜单栏可直接检查更新。在「设置 › 版本与更新」选择自动检查的频次和时间，或开启「接收 Beta 版本」试用新功能。关闭后保留当前版本，等待主线更新。")
                            tip("剪贴板", "选择文字后，点「去换行粘贴」可临时拼成一行。方向键选择，空格预览，回车或双击按设置粘贴或复制。⌘C 仅复制。文件和视频可用 ⌘R 在访达中显示。")
                            tip("暂停记录", "可以暂停 15 分钟、自定分钟数或一直暂停。暂停时仍可正常复制粘贴，恢复后只记录新复制的内容。")
                            tip("保存与隐私", "清理历史会删除未另存的录制副本，请及时保存。截图后需要遮盖敏感信息时，请先关闭自动复制和自动保存。")
                        }.padding(.trailing, 10)
                    } else {
                        KPGroup {
                            ForEach(ShortcutAction.captureCommands + [.history, .plainText] + ShortcutAction.pinCommands, id: \.self) { action in
                                if action != .allInOne { KPDivider() }
                                HStack(spacing: 10) {
                                    Image(systemName: action.icon).frame(width: 18).foregroundStyle(KP.muted)
                                    Text(action.title)
                                    Spacer()
                                    if keys.failures.contains(action) {
                                        Text("未启用").foregroundStyle(KP.muted)
                                    } else {
                                        KPKeyCap(keys.label(action))
                                    }
                                }.frame(height: 40)
                            }
                        }
                    }
                }
                .id(tips)
                .frame(height: 248)
                HStack {
                    Text(tips ? "按 Esc 关闭帮助" : "点快捷键旁的回转箭头可单独恢复默认组合键。")
                        .font(SettingsStyle.note).foregroundStyle(KP.muted)
                    Spacer()
                    Button("知道了", action: dismiss).keyboardShortcut(.defaultAction)
                        .buttonStyle(KPPrimaryButtonStyle()).focused($focused)
                }
            }
            .padding(22).frame(width: 504)
            .background(KP.background, in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24)
                .strokeBorder(KP.line, lineWidth: 0.6).allowsHitTesting(false))
            .compositingGroup().shadow(color: .black.opacity(0.16), radius: 24, y: 9)
            .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
            .onAppear { focused = true }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func tip(_ name: String, _ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(SettingsStyle.section).accessibilityAddTraits(.isHeader)
            Text(message).font(SettingsStyle.note).foregroundStyle(KP.muted)
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
    }
}
