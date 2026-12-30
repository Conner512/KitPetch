# 采集工具栏 A「轻雾横栏」逐项核对

以 0.7.6 Build 76 的 19738be 为基线。原始设计报告 KitPetch-Toolbar-Review.pdf 第 3–5 页列出 30 项现有能力，第 2、6、7 页给出方案 A 的尺寸、入口与边界。本次采用 A。交互原型 KitPetch-Toolbar.html 的索引可读，完整 HTML 和原图未能下载，无法确认每一个像素、动效曲线与原型完全一致。以下只列原生实现与验证。入口名称沿用产品原文。

普通屏使用 465 × 86 pt 的五项横栏。窄屏按相同按钮大小推导出 305 × 158 pt 的 3+2 排列，按可用宽高选择缩放较少的排法。左侧为关闭，右上角保留数字，悬停或键盘高亮显示完整动作。录制需先选范围，再明确点开始。选区下方、上方都放不下时尝试左右侧，单屏全屏没有框外空间时保留远端可操作控件和成品过滤。

| 编号 | 功能 | 实现与保留行为 | 本轮验证及边界 |
|---|---|---|---|
| 01 | 五项直达 | CapturePalette、CaptureTools、KitPetchApp 沿用 ⌥⇧S 和 1 区域、2 窗口、3 全屏、4 滚动、5 录制，先撤窗再派发 | CapturePaletteTests、CapturePaletteInteractionTests 验证数字键、小键盘和每一项首击 |
| 02 | 菜单分工 | MenuPreferences 保留三种录制预设、取字入口和滚动默认可见性，延时与 GIF 仍在选区内 | MenuPreferencesTests、CaptureControlsTests 验证菜单模型和操作，实际状态栏会话未测 |
| 03 | 尺寸和定位 | PaletteLayout 选鼠标所在屏的可用区，底部居中，底距不超过 52 pt | CapturePaletteTests、FogToolbarTests 覆盖负坐标、短屏、窄屏和提示边界 |
| 04 | 悬停和键盘 | 保留左右循环、双行上下、回车和空格确认，短标签另配中英文完整提示 | CapturePaletteTests、FogToolbarTests、CapturePaletteInteractionTests 验证按键与提示。真实鼠标悬停、VoiceOver 待读屏验证 |
| 05 | 首击与关闭 | 非激活面板带微弱底衬，间隙无动作，提示窗被动。保留左侧关闭、Esc、外点、失焦、换屏、空间变更和睡眠关闭 | 离屏派发验证首击、间隙、Esc 和重开。WindowServer 命中测试因无桌面跳过，换空间和睡眠仅核对代码 |
| 06 | 多屏选区 | RegionPanel 每屏独立输入，可从菜单栏或 Dock 起拖，手势裁至起始屏，切换选框清旧框 | MenuBarSelectionTests、RegionPickerTests 验证模拟边界。未连接多倍率实屏 |
| 07 | 重选与调整 | 点截图栏左端框选按钮清除选框，保留延时。支持移动、八点、四边、⌥ 重选、像素对齐及 2 / 32 pt 最小边长 | RegionPickerTests、RecentCaptureRegionTests 验证反拖、移动、缩放和尺寸 |
| 08 | 明暗与命中 | 保留框外 40% 黑色、框内 1% 灰色接收点击、拖动实时尺寸、运行时分离遮罩和边线。工具条间隙不重选 | ActiveMaskTests、ScrollOutlineTests、FogToolbarTests 验证像素、被动性和误点 |
| 09 | 像素与提交 | 无框禁用、正整数校验、左上锚定、越界内移、输入时不跳位，录制回车不启动 | RegionPickerTests、RecentCaptureRegionTests 验证有效和异常尺寸、回车提交 |
| 10 | 最近选框 | 保留显示器身份、尺寸、倍率与旋转匹配，仅区域截图和默认区域录制共用，取消不写入 | RecentCaptureRegionTests 使用独立合成记录验证恢复和取消 |
| 11 | 区域确认 | 全屏键扩至当前屏，按钮或回车确认，右键、Esc、⌘. 和取消退出，优先下方和上方间隔 16 pt | RecentCaptureRegionTests、MenuBarSelectionTests、FogToolbarTests 验证确认、重选及侧向避让，其余取消路径核对代码 |
| 12 | 本次延时 | 选定区域后才出现时钟，立即或 3、5、10 秒，仍需确认，选择不进入最近记录 | AreaDelayTests 验证各档、勾选、重新打开默认值及双语文案 |
| 13 | 倒计时 | 确认后移除选择器，保留被动遮罩和提示，Esc 绑定失败、屏幕或空间变更中止 | AreaDelayTests、HotKeysTests 验证计时和取消，未实际拍摄桌面 |
| 14 | 窗口截图 | 点按抬起后捕获独立窗口，保留 ⇧ 透明背景，长窗口名与提示限在当前屏可用区 | WindowCaptureStyleTests、CaptureGeometryTests 验证样式和几何，真实跨屏窗口与系统阴影未测 |
| 15 | 全屏截图 | 第 3 项进入点屏；与区域工具的全屏选框区分。窗口、全屏提示支持中英文 | CapturePaletteInteractionTests、CaptureWindowSourceTests 验证入口和来源，点屏指针与提示仅核对代码 |
| 16 | 滚动选区 | 手动、自动直接启动，回车默认手动，缺少控制权限保留原处理 | RegionPickerTests、ScrollStartTests 验证入口、重试和取消，实际授权弹窗未触发 |
| 17 | 滚动交接 | CaptureHUD 与选择器共用位置，下上间隔 10 pt，可侧向避让，最大 620 × 66，宽低于 530 时高 102 | CaptureBarRevisionTests、CaptureControlsTests、FogToolbarTests 验证交接、边缘和可用区 |
| 18 | 滚动进度 | 保留拖动、拼接高度与帧数、满足条件时显示局部图，长图预览固定顶边并避让 | ScrollPreviewTests、CaptureBarRevisionTests 验证合成长图位置和缩略图 |
| 19 | 自动转手动 | 保留首帧后转手动、受阻重试和停止派发滚轮 | CaptureBarRevisionTests、ScrollRecoveryTests、ScrollHitTests 验证状态与事件条件 |
| 20 | 完成与放弃 | 保留完成、放弃、拼接状态以及页面变化停止逻辑 | ScrollCaptureTests、ScrollStartTests 验证策略和状态，外部窗口实际变化、首屏提示仅核对代码 |
| 21 | 录制入口 | 第 5 项保持默认区域录制，窗口和全屏菜单只改变起始选区，有效选框后需点开始 | RegionPickerTests、MenuPreferencesTests 涵盖启动、快捷入口与禁用条件 |
| 22 | 窗口与全屏录制 | 只按当前屏交集固定矩形，满屏后原键切换重新框选，保留格式 | RecordingPlacementTests、RecentCaptureRegionTests 验证几何与重选，不追踪实际窗口 |
| 23 | 格式和时长 | 保留 GIF、MP4、MOV，偏好仅保存视频格式，GIF 30 秒、视频 10 分钟上限，不录音 | CaptureControlsTests、RegionPickerTests 验证顺序、时限、选择和锁定 |
| 24 | 尺寸和输出 | 选区栏最大宽 620，屏宽低于 642 时双行；保留源像素输入、GIF 与视频输出限制 | FogToolbarTests 双语测试 10 种宽度、3 种工具、选前选后共 120 个组合；ScreenRecorderTests 验证尺寸计算 |
| 25 | 接管路径 | 保留防重复点击、先构造过滤器再交接，正式运行仍走 RecordingHUD 和 RecordingControls | RegionPickerTests、RecordingControlsTests 验证控件与交接。真实独立窗口接管未测 |
| 26 | 录制位置 | 保留自动、固定、菜单栏位置及下上右左顺序，框外固定不可拖 | RecordingPlacementTests 模拟选区与屏幕几何 |
| 27 | 菜单栏与折叠 | 保留 258 × 58 / 312 × 58 尺寸、计时器避让、离开 5 秒收起，不修改 Island | RecordingPlacementTests 验证几何和计时。真实菜单栏、刘海和多窗折叠未测 |
| 28 | 录制与保存 | 维持准备、批注、暂停、继续、停止和保存语义，暂停冻结计时 | RecordingToolbarMotionTests 和 FogToolbarTests 验证交接时沿用原玻璃底板及英文暂停与停止按钮命中。RecordingControlsTests、RecordingPauseTests 验证状态，RecordingInkOutputTests 验证合成 GIF 和 MOV。H.264 编码器不可用 |
| 29 | 切换与并行 | 保留选取时切换、启动或保存等待、共用键结束、录制期间另截静图和临时隐藏 | HotKeysTests、CaptureShortcutCancellationTests 验证路由及取消 |
| 30 | 控件与成品隔离 | 入口和提示先撤窗，短期留存窗口 ID 排除旧快照。延时、滚动、录制保留按进程排除，无法建立过滤则中止 | CaptureVisibilityTests、AreaDelayTests、RecordingInkOutputTests 验证排除规则及合成输出。真实延时、长图和视频逐帧无入镜仍待桌面验收 |

## 测试与图片

独立工具栏回归共 174 项，168 项通过，6 项跳过，0 失败。跳过项涉及 WindowServer 命中、实际状态栏、录制 HUD、系统窗口阴影，以及两项依赖 H.264 的测试。最终集成结果另记。未申请任何额外权限。深浅中英文和紧凑图由 SwiftUI ImageRenderer 绘制，按键 GIF 是真实方向键状态机驱动的六帧界面序列，不代表实时录屏或实际合成器帧率。选区图用离屏 AppKit 控件和项目内的合成日程。减少透明度与减少动态效果保留系统开关分支，本轮未改动电脑系统设置。
