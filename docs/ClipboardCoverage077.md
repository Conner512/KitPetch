# 剪贴板 A · 双栏速览

本地候选使用 SwiftUI 的纵向历史与独立预览，保留 AppKit 底部面板、快捷键路由和原有历史服务。常用宽度为 960–1080 点，高度以 440 点为目标，按照当前屏幕可用范围收缩。宽度不足 500 点时改为上方列表、下方预览，操作区仍固定。面板按历史版本号校验图像与文字，未更改数据库、保留期限、排除规则和权限。

下表根据本次确认范围、原任务能核对的功能说明和 0.7.6 的产品代码重建。原型 HTML 的动态内容和原始覆盖表在本次环境中未能完整读取，编号仅供本次验收，不能据此认定已完成原稿逐像素比对。测试均使用合成资料。文中「原生」指 SwiftUI / AppKit 本地渲染、事件或面板测试，「回归」指既有机制的自动化测试，「核对」指代码检查，仍需人工实测。

| 编号 | 功能与边界 | 本地证据 |
| --- | --- | --- |
| 01 | 菜单栏进入剪贴板 | 回归 · MenuPreferencesTests、InterfaceEntryTests |
| 02 | 保留 ⌥⇧V 和用户自定义快捷键 | 回归 · HotKeysTests |
| 03 | 从当前显示器底部呼出 | 原生 · InterfaceEntryTests、HistoryMotionTests |
| 04 | 负坐标屏和短 Dock 不跨屏 | 回归 · HistoryPanelLayoutTests、HistoryMotionTests |
| 05 | 保留系统液态玻璃与早期系统回退 | 回归 · ClipboardGlassTests。真实桌面透光待验 |
| 06 | 减少透明度或提高对比度用实底 | 回归 · ClipboardGlassTests |
| 07 | 减少动态效果改为淡入淡出 | 核对 · HistoryMotion.present 和 dismiss，系统开关待验 |
| 08 | 深色、浅色与中英文布局 | 原生 · ClipboardSplitTests |
| 09 | 窄窗口保留列表、大预览与操作 | 原生 · ClipboardSplitTests、HistoryPanelLayoutTests |
| 10 | 纵向历史惰性加载，常规面板展示六条完整记录 | 原生 · ClipboardSplitTests |
| 11 | 鼠标滚轮与触控板原生纵向滚动 | 核对 · HistoryPanelView.list，实体设备待验 |
| 12 | 点击外部和切换应用关闭 | 回归 · HistoryDismissalTests |
| 13 | 菜单、子窗口和弹窗内点击保持面板 | 回归 · HistoryDismissalTests |
| 14 | 单击选中，右侧独立大预览 | 原生 · ClipboardSplitTests |
| 15 | 双击文字与图片执行主操作 | 原生 · ClipboardSplitTests |
| 16 | 双击文件或视频只复制引用 | 原生 · ClipboardSplitTests；回归 · FilePanelTests |
| 17 | 预览切换不移动底部操作 | 原生 · HistoryTextPanelTests、ClipboardSplitTests |
| 18 | 右键及更多菜单对准原条目 | 核对 · HistoryCommands.menu 和 execute |
| 19 | 四方向键切换并滚入当前行 | 原生 · ClipboardSplitTests 触发面板的键事件处理 |
| 20 | 回车和小键盘回车执行主操作 | 原生 · ClipboardSplitTests；核对 · keyDown |
| 21 | 空格打开独立大图、全文或位置 | 原生 · ClipboardSplitTests；核对 · showQuickLook |
| 22 | ⌘C 仅复制 | 原生 · ClipboardSplitTests；回归 · ClipboardWorkflowTests |
| 23 | ⌘F、Tab、输入框删除键不误删历史 | 原生 · ClipboardSplitTests |
| 24 | Esc 关闭，优先退出收藏编辑或多选 | 原生 · ClipboardSplitTests；核对 · keyDown |
| 25 | Delete 和前向删除，忽略长按重复 | 原生 · ClipboardSplitTests；核对 · keyDown |
| 26 | 历史来源、前台推断与未知来源 | 回归 · ClipboardSourceTests、ClipboardSplitTests |
| 27 | 列表和预览显示相对时间，可查看具体时刻 | 原生 · ClipboardSplitTests |
| 28 | 全部与文本筛选 | 原生 · HistoryMergePanelTests、ClipboardSplitTests |
| 29 | 图片与截图筛选 | 原生 · ClipboardServiceTests |
| 30 | 文件筛选保留文件夹、GIF 和混合选择 | 回归 · FilePanelTests |
| 31 | 视频独立筛选 | 原生 · RecordingClipTests |
| 32 | 收藏独立入口 | 原生 · HistoryTextPanelTests |
| 33 | 搜索历史正文，包括旧记录 | 回归 · HistoryStoreTests |
| 34 | 搜索文件名，保持原有检索范围 | 回归 · FileHistoryStoreTests |
| 35 | 收藏名称和内容检索 | 回归 · TextTemplateTests |
| 36 | OCR 不并入历史搜索，查询防抖期不发送旧结果 | 核对 · results、query 和 HistoryStore.matches |
| 37 | 空库、空视频、空收藏和无结果清除 | 核对 · HistoryPanelView.empty；原生 · LayoutTests |
| 38 | 网址仅以文本显示，不能自动打开或联网 | 回归 · HistoryPanelLayoutTests |
| 39 | 长文本摘要有界，粘贴和独立预览使用全文 | 回归 · HistoryTextSelectionTests；核对 · textPreview |
| 40 | 拖出文本和 PNG 前重新校验版本 | 回归 · WorkflowTests、ComparisonDropTests |
| 41 | 文件不生成可能丢失多选的单一拖放对象 | 回归 · FilePanelTests |
| 42 | 单文件及多文件名称、格式、数量和顺序 | 原生 · ClipboardSplitTests；回归 · FileHistoryStoreTests |
| 43 | 外部视频只显示格式和位置，不自动读文件 | 回归 · FilePanelTests；核对 · HistoryFilePreview |
| 44 | 内部录制和 GIF 可看封面，在预览区播放、暂停，切换或关闭即停止 | 原生 · RecordingClipTests、InterfaceEntryTests |
| 45 | ⌘R 与访达入口，跨目录先看位置 | 核对 · keyDown、perform(.reveal) |
| 46 | 图片列表缩略图、独立高清预览和尺寸 | 原生 · ClipboardSplitTests |
| 47 | 编辑图片后同一 ID 不重用旧像素或旧 OCR | 原生 · ClipboardSplitTests；回归 · ImageTextFlowTests、HistoryStoreTests |
| 48 | 编辑图片并从原记录提交 | 原生 · InterfaceEntryTests |
| 49 | 图片另存操作 | 核对 · HistoryInspector 和 perform(.save) |
| 50 | 图片置顶贴图和 Tab 焦点 | 核对 · HistoryInspector、keyDown 和 perform(.pin) |
| 51 | 图片识别按可访问版本请求，暂停、关闭和排除有效 | 回归 · ImageTextFlowTests、HistoryTextPanelTests |
| 52 | 在图片和识别文字间切换 | 原生 · HistoryTextPanelTests |
| 53 | 单独复制 OCR 或粘贴到已确认输入框 | 原生 · HistoryTextPanelTests；回归 · ImageTextFlowTests |
| 54 | 仅复制与活动应用两种粘贴偏好 | 回归 · ClipboardWorkflowTests |
| 55 | 全局纯文本快捷键，保留原格式恢复机制 | 回归 · ClipboardServiceTests |
| 56 | 面板纯文本操作不重读外部剪贴板 | 回归 · ClipboardWorkflowTests；核对 · HistoryCommands |
| 57 | 去换行仅移除本次输出的 CR / LF | 原生 · HistoryTextPanelTests；回归 · HistoryTextSelectionTests |
| 58 | 收藏命名、重命名与输入校验 | 回归 · TextTemplateTests、HistoryTextPanelTests |
| 59 | 移除收藏需确认，保留原始记录 | 核对 · HistoryTemplateEditor；回归 · TextTemplateTests |
| 60 | 清空历史、过期和重启不清空收藏 | 回归 · TextTemplateTests |
| 61 | 多选只接受历史文本，拒绝图片、文件和模板 | 原生 · HistoryMergePanelTests |
| 62 | 按点选顺序编号，切换筛选保留已选项 | 原生 · HistoryMergePanelTests |
| 63 | 取消选择、自主取消全部或再次进入多选 | 原生 · HistoryMergePanelTests |
| 64 | 合并复制与合并粘贴，对未确认目标仅复制 | 回归 · HistoryTextSelectionTests |
| 65 | 已选条目变更时整组失效，防止部分或重复提交 | 原生 · HistoryMergePanelTests；回归 · HistoryTextSelectionTests |
| 66 | 暂停 15 分钟、自定义期限、一直暂停和恢复 | 回归 · HistoryPauseTests |
| 67 | 关闭历史和恢复时不补录 | 回归 · ClipboardServiceTests、HistoryPauseTests |
| 68 | 设置入口与隐私排除、敏感标记 | 核对 · perform(.settings)；回归 · ClipboardServiceTests |
| 69 | 系统拒绝访问时保持原有权限流程 | 回归 · ClipboardServiceTests |
| 70 | 重启、旧库、去重、保留时长和存储上限 | 回归 · HistoryStoreTests、HistoryDiskUsageTests、FileHistoryStoreTests |
| 71 | 清空、保留期缩短、删除与过期不恢复旧内容 | 回归 · ClipboardWorkflowTests、HistoryStoreTests |
| 72 | 删除文件记录不删除原文件，托管录制沿用确认 | 回归 · FileHistoryStoreTests、RecordingClipboardTests；核对 · perform(.delete) |
| 73 | 打开、浏览、切换工具栏和取消不删除记录或收藏 | 原生 · InterfaceEntryTests、ClipboardSplitTests |

## 原生验收资料

通过 XCTest 的 NSHostingView 离屏渲染，背景使用与控件同色系的本地实底，未拍摄用户桌面。GIF 使用正式 HistorySlide 曲线采样原生视图帧。它可检查方向、裁切和布局，不能衡量真实显示器刷新率、实时掉帧或桌面折射。鼠标测试将事件直接派发到合成窗口，键盘测试调用该窗口的实际事件处理器。全局物理快捷键、实际跨屏切换与第三方应用焦点恢复仍需在目标环境体验。
