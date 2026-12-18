import SwiftUI
import ServiceManagement

@MainActor
struct SettingsView: View {
    @ObservedObject var controller: AppController
    @ViewState var showPermissionHelp = false
    var readPermissions: () -> PermissionStatus = { .current }
    var readClipboardNote: (ClipboardService) -> String? = { $0.accessNote }
    @ViewState private var isLogin = false
    @ViewState private var pendingLogin = false
    @ViewState private var permissions = PermissionStatus()
    @ViewState private var recovering: PermissionRecovery?
    @ViewState private var clipboardNote: String?
    @StateObject private var musicAccess = MusicAuthorization()
    @ViewState private var loadedExclusions = false
    @ViewState private var incompleteExclusions = false
    @ViewState private var installedExclusions = [ExcludedApp]()
    private var section: SettingsSection { controller.section }
    private var prefs: Preferences { controller.prefs }
    private var version: String {
        guard Bundle.main.bundleIdentifier == PermissionRecovery.appID,
              let release = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            // A SwiftPM preview runs in the test host, not the packaged bundle.
            return ProcessInfo.processInfo.environment["KITPETCH_PREVIEW_VERSION"] ?? "开发版"
        }
        return "\(release) (\(build))"
    }

    @ViewState private var previewExampleVisible = false
    private var search: String { controller.settingsSearch.trimmingCharacters(in: .whitespacesAndNewlines) }
    @ViewState private var exclusionSearch = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsStyle.groupSpacing) {
                if search.isEmpty {
                    switch section {
                    case .general: general
                    case .screenshot: screenshot
                    case .clipboard: clipboard
                    case .island: island
                    case .hotkeys: ShortcutSettings(keys: controller.keys)
                    case .privacy: privacy
                    case .updates: updates
                    }
                } else {
                    searchResults
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .frame(maxWidth: 806, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .id(section)
        .background(KP.background)
        .background {
            Button("搜索设置") {
                let accessories = controller.settings?.titlebarAccessoryViewControllers
                (accessories?.first { $0 is SettingsTitlebar } as? SettingsTitlebar)?.focusSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
            .frame(width: 0, height: 0).clipped().opacity(0)
            .accessibilityHidden(true)
        }
        .disabled(controller.showingSettingsHelp)
        .accessibilityHidden(controller.showingSettingsHelp)
        .overlay {
            if controller.showingSettingsHelp {
                SettingsHelp(keys: controller.keys) { controller.showingSettingsHelp = false }
            }
        }
        .font(SettingsStyle.body).tint(KP.accent)
        .onAppear(perform: refresh)
        .onChange(of: section) { _, _ in
            controller.settingsSearch = ""
            previewExampleVisible = false
            exclusionSearch = ""
            refresh()
        }
        .onChange(of: controller.showingSettingsHelp) { _, visible in
            if visible { controller.keys.cancelRecording() }
        }
        .onChange(of: prefs.recording) { _, _ in refreshClipboardNote() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            if section == .privacy || section == .clipboard, let w = event.object as? NSWindow, w === controller.settings { refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onExitCommand {
            if controller.showingSettingsHelp { controller.showingSettingsHelp = false }
            else if !controller.settingsSearch.isEmpty { controller.settingsSearch = "" }
            else if !exclusionSearch.isEmpty { exclusionSearch = "" }
            else { controller.settings?.performClose(nil) }
        }
    }

    @ViewBuilder private var searchResults: some View {
        let results = SettingsSection.results(for: search)
        if results.isEmpty {
            ContentUnavailableView {
                Label("没有匹配的设置", systemImage: "magnifyingglass")
            } actions: {
                Button("清除搜索") { controller.settingsSearch = "" }
            }
            .padding(.top, 44)
        } else {
            SettingsGroup("搜索结果") {
                ForEach(results, id: \.self) { tab in
                    if tab != results.first { divider }
                    Button {
                        controller.selectSettingsPane(tab)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: tab.icon)
                                .frame(width: 24).font(.system(size: 18)).foregroundStyle(KP.accent)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(tab.title).fontWeight(.medium)
                                hint(tab.subtitle)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.callout).foregroundStyle(KP.muted)
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func refresh() {
        if section == .general {
            let status = SMAppService.mainApp.status
            isLogin = status == .enabled || status == .requiresApproval
            pendingLogin = status == .requiresApproval
        }
        if section == .privacy {
            permissions = readPermissions()
            refreshExclusions()
        }
        refreshClipboardNote()
    }

    private func refreshClipboardNote() {
        guard section == .privacy || section == .clipboard else { return }
        clipboardNote = prefs.recording ? readClipboardNote(controller.clipboard) : nil
    }

    private func refreshExclusions() {
        let scan = ExcludedApp.scan(prefs.excluded, preferredURLs: controller.preferredExclusionURLs)
        installedExclusions = scan.apps
        incompleteExclusions = scan.incomplete
        loadedExclusions = true
    }

    private var divider: some View { KPDivider() }

    private func hint(_ message: String) -> some View {
        Text(message).font(SettingsStyle.note).foregroundStyle(KP.muted)
            .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }

    private func row<Content: View>(_ title: String, _ note: String = "", @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                if !note.isEmpty { hint(note) }
            }
            Spacer(minLength: 0)
            content()
        }
        .padding(.vertical, 8).frame(minHeight: note.isEmpty ? SettingsStyle.rowHeight : SettingsStyle.detailHeight)
    }

    private func toggle(_ title: String, _ note: String, _ value: Binding<Bool>) -> some View {
        row(title, note) {
            Toggle(title, isOn: value).toggleStyle(KPSettingSwitch())
        }
    }

    @ViewBuilder private var general: some View {
        KPGroup {
            toggle("登录时启动", "", Binding(get: { isLogin }, set: {
                controller.setLogin($0); refresh()
            }))
            if pendingLogin { Button("在系统设置中批准登录项…") { SMAppService.openSystemSettingsLoginItems() }.padding(.bottom, 10) }
            divider
            row("外观") {
                Picker("外观", selection: $controller.prefs.appearance) {
                    ForEach(Appearance.allCases, id: \.self) { style in Text(style.rawValue).tag(style) }
                }.pickerStyle(.segmented).settingsPicker(width: 236)
            }
        }
        SettingsGroup("快速开始") {
            ForEach([ShortcutAction.allInOne, .area, .window, .screen, .screenText, .history], id: \.self) { key in
                if key != .allInOne { divider }
                HStack(spacing: 12) {
                    Text(key.title).fontWeight(.medium)
                    Spacer()
                    if controller.keys.failures.contains(key) { hint("未启用") }
                    KPKeyCap(controller.keys.label(key))
                    Button { controller.handle(key) } label: {
                        Text(key == .history || key == .allInOne ? "打开" : key == .screenText ? "取字" : "截图").frame(width: 44)
                    }.accessibilityLabel(key.title).disabled(controller.isCapturing)
                }.frame(minHeight: SettingsStyle.rowHeight)
            }
        }
        KPGroup {
            Button { controller.section = .hotkeys } label: {
                row("修改快捷键") {
                    Image(systemName: "chevron.right").font(SettingsStyle.note).foregroundStyle(KP.muted)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            divider
            Button { controller.showingSettingsHelp = true } label: {
                row("使用帮助") {
                    Image(systemName: "chevron.right").font(SettingsStyle.note).foregroundStyle(KP.muted)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private var playbackSelection: Binding<PlaybackSource> {
        Binding(get: { controller.prefs.playbackSource }, set: { source in
            guard controller.prefs.musicControls else { return }
            // AppKit may deliver the segmented action during SwiftUI's view
            // update. Publish after that update and compare at commit time so
            // quick successive choices keep the last selection.
            DispatchQueue.main.async { [controller] in
                guard controller.prefs.musicControls, controller.prefs.playbackSource != source else { return }
                controller.prefs.playbackSource = source
            }
        })
    }

    private var islandHint: String {
        switch (prefs.musicControls, prefs.fileTray) {
        case (true, true): return "点按灵动岛回到上次使用的功能，展开后点右上角切换。移开指针后自动收起。"
        case (true, false): return "点按灵动岛打开播放控制，移开指针后自动收起。"
        case (false, true): return "点按灵动岛或拖入文件打开托盘，移开指针后自动收起。"
        case (false, false): return "开启下方任一功能，即可在主屏顶部中央使用灵动岛。"
        }
    }

    private var playbackHint: String {
        if prefs.musicControls {
            switch musicAccess.status {
            case .notRunning:
                return prefs.playbackSource == .system
                    ? "跟随系统播放。如需 Apple Music 封面，请打开「音乐」并返回此页授权。"
                    : "请打开「音乐」并返回此页，授权读取专辑封面和播放进度。"
            case .requesting: return "允许控制「音乐」后，即可读取当前曲目的封面和播放进度。"
            case .denied: return "请在「自动化」中允许 KitPetch 控制「音乐」，以读取封面和播放进度。"
            case .failed: return "暂时无法检查「音乐」的自动化权限，请稍后重试。"
            case .granted, nil: break
            }
        }
        return prefs.playbackSource == .system
            ? "显示系统或播放器提供的媒体信息，忽略单纯的音频输出。"
            : "只显示「音乐」的当前曲目、专辑封面和播放进度。"
    }

    private func openMusicForAuthorization() {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: MusicAuthorization.identifier) else {
            controller.toast("未找到「音乐」应用。", warning: true)
            return
        }
        // Only the explicit button launches Music. Leave Settings in front
        // so consent can be handled without sending a playback command.
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        workspace.openApplication(at: url, configuration: options) { _, error in
            Task { @MainActor in
                if error != nil { controller.toast("暂时无法打开「音乐」。", warning: true) }
                else if controller.section == .island { checkMusicAccess() }
            }
        }
    }

    private func checkMusicAccess() {
        // Offscreen previews have no settings window. Do not ask for
        // permissions on app launch, when browsing other tabs, or on hover.
        guard controller.settings != nil else { return }
        musicAccess.update(enabled: prefs.musicControls, canPrompt: { [weak controller] in
            guard let controller else { return false }
            return controller.prefs.musicControls && controller.section == .island &&
                controller.settingsSearch.isEmpty && !controller.showingSettingsHelp &&
                controller.settings?.isKeyWindow == true
        }, onGrant: { [weak controller] in
            controller?.shelf.refreshAfterMusicAuthorization()
        })
    }

    @ViewBuilder private var island: some View {
        VStack(spacing: 10) {
            IslandSettingsPreview(filesEnabled: prefs.fileTray, musicEnabled: prefs.musicControls)
                .id([prefs.fileTray, prefs.musicControls])
                .containerRelativeFrame(.vertical) { length, _ in
                    min(248, max(146, length - 332))
                }
            hint(islandHint)
                .multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity)
        KPGroup {
            toggle("文件托盘", "将文件拖到灵动岛即可暂存，随后可拖到其他应用或复制文件名。",
                   $controller.prefs.fileTray)
            divider
            row("播放控制", playbackHint) {
                if prefs.musicControls && musicAccess.status == .notRunning {
                    Button("打开音乐…", action: openMusicForAuthorization)
                } else if prefs.musicControls && musicAccess.status == .denied {
                    Button("打开自动化…") { controller.privacyPane("Privacy_Automation") }
                } else if prefs.musicControls && musicAccess.status == .failed {
                    Button("重试") { checkMusicAccess() }
                }
                Toggle("播放控制", isOn: $controller.prefs.musicControls).toggleStyle(KPSettingSwitch())
            }
            divider
            row("播放来源") {
                Picker("播放来源", selection: playbackSelection) {
                    ForEach(PlaybackSource.allCases, id: \.self) { source in
                        Text(source.title).tag(source)
                    }
                }
                .pickerStyle(.segmented).settingsPicker(width: 236)
                .disabled(!prefs.musicControls)
            }
            divider
            toggle("截图和录制时隐藏灵动岛", "关闭时保持收起，不响应鼠标操作。选区覆盖菜单栏时可能拍到灵动岛。",
                   $controller.prefs.hideIslandDuringCapture)
        }
        .onChange(of: prefs.musicControls, initial: true) { _, _ in checkMusicAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === controller.settings { checkMusicAccess() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if controller.settings?.isKeyWindow == true { checkMusicAccess() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == MusicAuthorization.identifier,
                  controller.settings?.isKeyWindow == true else { return }
            checkMusicAccess()
        }
    }

    @ViewBuilder private var screenshot: some View {
        SettingsGroup("截图后") {
            toggle("自动复制截图", "", Binding(get: { prefs.autoCopy }, set: { enabled in
                var updated = controller.prefs
                updated.autoCopy = enabled
                controller.updateComparisonPreferences(updated)
            }))
                .help("复制到系统剪贴板。历史记录由剪贴板设置控制。")
            divider
            toggle("显示悬浮预览", "", $controller.prefs.showPreview)
                .help("从屏幕角落快速编辑、保存或置顶贴图。")
            if !prefs.autoCopy && !prefs.showPreview && !prefs.autoSave {
                hint("截图将直接进入编辑器。").padding(.bottom, 10)
            }
        }
        ComparisonSettings(controller: controller, usage: controller.comparisons, store: controller.store)
        WindowCaptureSettings(controller: controller)
        SettingsGroup("悬浮预览") {
            row("出现位置") {
                Button { previewExampleVisible.toggle() } label: {
                    Image(systemName: prefs.previewOnLeft ? "rectangle.inset.bottomleft.filled" : "rectangle.inset.bottomright.filled")
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(KP.muted)
                .accessibilityLabel("查看位置示意图").help("查看位置示意图")
                .popover(isPresented: $previewExampleVisible) { ExamplePreview(prefs: prefs).padding(10) }
                Picker("出现位置", selection: $controller.prefs.previewOnLeft) {
                    Text("右下角").tag(false)
                    Text("左下角").tag(true)
                }.settingsPicker()
            }
            divider
            row("停留时间") { PreviewTimePicker(seconds: $controller.prefs.previewSeconds) }
                .help("每张截图独立计时，悬停时暂停。按住 ⌥ 点关闭可关闭全部。")
            if prefs.showPreview && !prefs.autoCopy && !prefs.autoSave {
                hint("尚未复制或保存的截图会保留到你处理。").padding(.bottom, 10)
            }
        }
        .disabled(!prefs.showPreview)
        SettingsGroup("保存与格式") {
            toggle("自动保存截图", prefs.autoSave ? "保存编辑前的原图，后续遮盖不会改动已保存的文件。" : "", $controller.prefs.autoSave)
            divider
            HStack(spacing: 8) {
                Text("保存位置").fontWeight(.medium).fixedSize()
                Spacer(minLength: 0)
                Image(systemName: "folder.fill").foregroundStyle(KP.accent).accessibilityHidden(true)
                Text(prefs.folder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "图片 / KitPetch")
                    .font(SettingsStyle.note).foregroundStyle(KP.muted)
                    .lineLimit(1).truncationMode(.middle).help(prefs.directory.path)
                Button { controller.pickFolder() } label: {
                    Text("更改…").frame(width: 54)
                }.padding(.leading, 8).fixedSize()
            }.frame(minHeight: SettingsStyle.rowHeight)
            divider
            row("图片格式") {
                Picker("图片格式", selection: $controller.prefs.stillFormat) {
                    ForEach(StillFormat.allCases, id: \.self) { format in Text(format.title).tag(format) }
                }.settingsPicker()
            }.help("剪贴板与历史始终保留无损 PNG。")
            divider
            row("视频格式") {
                Picker("视频格式", selection: $controller.prefs.videoFormat) {
                    Text("MP4").tag(RecordingFormat.mp4)
                    Text("MOV").tag(RecordingFormat.mov)
                }.pickerStyle(.segmented).settingsPicker(width: 168)
            }.help("默认使用所选视频格式。开始录制前可临时选择 GIF、MP4 或 MOV。")
        }
    }

    private var clipboard: some View {
        ClipboardSettings(controller: controller, keys: controller.keys, store: controller.store,
                          clipboardNote: clipboardNote)
    }

    private var exclusionResults: [ExcludedApp] {
        let query = exclusionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? installedExclusions : installedExclusions.filter { $0.name.localizedStandardContains(query) }
    }

    @ViewBuilder private var privacy: some View {
        SettingsGroup("系统权限") {
            row(PermissionLabels.screen, "用于截图、滚动截图及无声录屏") {
                permission(permissions.screen) { controller.requestScreen() }
            }
            divider
            row(PermissionLabels.directPaste, permissions.accessibility && !permissions.postEvents
                ? "还需允许发送快捷键，暂时可手动按 ⌘V"
                : "用于直接粘贴和向指定窗口自动滚动") {
                permission(permissions.directPaste) { controller.requestAccessibility() }
            }
            if !permissions.screen || !permissions.directPaste {
                hint("如未自动定位，请在“系统设置 › 隐私与安全”中选择上方对应的权限。").padding(.bottom, 9)
            }
            if let clipboardNote, prefs.recording {
                Label { hint(clipboardNote) } icon: {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(KP.accent)
                }.padding(.vertical, 8)
            }
            divider
            HStack(spacing: 12) {
                Button {
                    showPermissionHelp.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text("权限帮助").fontWeight(.medium)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .rotationEffect(.degrees(showPermissionHelp ? 90 : 0)).foregroundStyle(KP.muted)
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("已授权但仍无法使用时，查看排查步骤")
                .accessibilityValue(showPermissionHelp ? "已展开" : "已收起")
                Button("刷新状态") { refresh() }
            }.frame(minHeight: SettingsStyle.rowHeight)
            if showPermissionHelp {
                permissionHelp.padding(.bottom, 14)
            }
        }.disabled(recovering != nil)
        SettingsGroup("排除的应用") {
            row("从剪贴板历史和截图对照中排除", "默认排除密码管理器。点按截图浮窗的锁可查看原因。仅显示已安装的应用，卸载后保留规则。新增排除将清理该来源的对照截图。") {
                Button { controller.addExclusion(); exclusionSearch = ""; refreshExclusions() } label: {
                    Label("添加应用…", systemImage: "plus")
                }.fixedSize()
            }
            if installedExclusions.count > 3 || !exclusionSearch.isEmpty {
                KPSettingsSearch(text: $exclusionSearch, placeholder: "查找排除的应用").padding(.vertical, 8)
            }
            if !loadedExclusions {
                ProgressView().controlSize(.small).padding(.vertical, 10)
            } else if exclusionResults.isEmpty {
                divider
                if !exclusionSearch.isEmpty {
                    row("没有匹配的应用") { Button("清除搜索") { exclusionSearch = "" } }
                } else if !incompleteExclusions {
                    hint(prefs.excluded.isEmpty ? "暂无排除项" : "没有找到已安装的排除应用。安装后可刷新状态。").padding(.vertical, 12)
                }
            }
            if incompleteExclusions {
                row("部分应用信息读取失败", "已保留排除规则，暂时无法显示名称或图标") {
                    Button("重试") { refreshExclusions() }
                }
            }
            ForEach(exclusionResults) { app in
                divider
                HStack(spacing: 10) {
                    Image(nsImage: app.icon).resizable().scaledToFit()
                        .frame(width: 26, height: 26).accessibilityHidden(true)
                    Text(verbatim: app.name).lineLimit(1).truncationMode(.tail)
                    Spacer()
                    Button {
                        controller.removeExclusion(app.id)
                        refreshExclusions()
                    } label: { Image(systemName: "minus.circle").font(.system(size: 16)).foregroundStyle(KP.muted) }
                        .buttonStyle(.plain).help("移除排除项").accessibilityLabel("从排除列表移除\(app.name)")
                }.frame(minHeight: SettingsStyle.rowHeight)
            }
        }
        Label { hint("自动忽略带有敏感或临时标记的内容。处理机密信息时，建议暂停记录。") }
            icon: { Image(systemName: "hand.raised").foregroundStyle(KP.muted) }
            .padding(.horizontal, 5)
    }

    @ViewBuilder private func permission(_ allowed: Bool, request: @escaping () -> Void) -> some View {
        if allowed {
            Label("已允许", systemImage: "checkmark.circle").foregroundStyle(KP.color(0x087C70, 0x6BDEBE))
        } else {
            Button("前往授权…") { request(); refresh() }.fixedSize()
        }
    }

    private var permissionHelp: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("KitPetch \(version)").fontWeight(.medium)
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }
            }
            hint("系统可能仍保留旧版授权。请先退出 KitPetch，从“应用程序”打开新版。仍未生效时，可单独重新申请对应权限。")
            HStack {
                ForEach(PermissionRecovery.allCases, id: \.self) { service in
                    if service.needsReset(permissions) {
                        Button(service == .screen ? "重新授权录屏…" : "重新授权设备控制…") {
                            guard recovering == nil else { return }
                            recovering = service
                            Task { @MainActor in
                                await controller.recoverPermission(service)
                                recovering = nil
                                refresh()
                            }
                        }
                    }
                }
                if recovering != nil { ProgressView().controlSize(.small) }
            }
            hint("也可在“系统设置 › 隐私与安全”中选中相应权限下的旧 KitPetch，点“−”移除，再点“＋”添加“应用程序”中的新版。")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 6)
    }

    private var updates: some View {
        KPGroup {
            row("当前版本") {
                Text(verbatim: version).monospacedDigit().foregroundStyle(KP.muted)
                Button { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) } label: {
                    Image(systemName: "folder").frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain).help("在访达中显示").accessibilityLabel("在访达中显示")
            }
            divider
            if let offer = controller.updates.offer {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Circle().fill(.red).frame(width: 8, height: 8).accessibilityHidden(true)
                            Text("有可用更新").fontWeight(.semibold)
                        }
                        hint("KitPetch \(offer.version)（构建 \(offer.build)）")
                    }
                    Spacer(minLength: 0)
                    Button("查看新版本…") { controller.updates.check() }
                        .buttonStyle(KPPrimaryButtonStyle())
                        .disabled(!controller.updates.canCheck)
                }
                .padding(.vertical, 12)
            } else {
                row("在线更新", updateStatus) {
                    Button("检查更新…") { controller.updates.check() }
                        .disabled(!controller.updates.canCheck)
                }
            }
            divider
            row("自动检查更新") {
                UpdateScheduleControls(updates: controller.updates)
            }
            divider
            toggle("接收 Beta 版本", controller.updates.channelLocked ? "请在本次更新操作结束后再切换。" : "",
                   Binding(get: { controller.updates.betaEnabled }, set: controller.updates.setBetaEnabled))
                .disabled(controller.updates.channelLocked)
                .help("开启后从 GitHub 的 beta 分支检查更新，关闭后恢复到 main 分支。切换不会降级。")
            divider
            row("发布记录", "查看每次更新的功能和修复说明。") {
                Button("查看发布记录") { NSWorkspace.shared.open(AppUpdates.releases) }
            }
        }
    }

    private var updateStatus: String {
        if let reason = controller.updates.unavailable { return reason }
        if let date = controller.updates.lastCheck {
            return "上次检查于 " + date.formatted(date: .abbreviated, time: .shortened)
        }
        return "从 GitHub 获取版本信息，安装前会询问你。"
    }
}

private struct PreviewTimePicker: View {
    @Binding var seconds: Int
    @ViewState private var showCustom = false
    @ViewState private var input = ""

    private var options: [Int] {
        PreviewTiming.presets.contains(seconds) ? PreviewTiming.presets : [seconds] + PreviewTiming.presets
    }

    var body: some View {
        Picker("停留时间", selection: Binding(get: { seconds }, set: { proposed in
            if proposed == -1 {
                input = String(seconds == 0 ? PreviewTiming.defaultSeconds : seconds)
                showCustom = true
            } else { seconds = proposed }
        })) {
            ForEach(options, id: \.self) { n in Text(PreviewTiming.label(n)).tag(n) }
            Divider()
            Text("自定义…").tag(-1)
        }
        .settingsPicker()
        .popover(isPresented: $showCustom) {
            VStack(alignment: .leading, spacing: 12) {
                Text("自定义停留时间").font(.headline)
                HStack {
                    TextField("1–3600", text: $input)
                        .textFieldStyle(.roundedBorder).onSubmit(apply)
                    Text("秒")
                }
                Text("可输入 1 至 3600 的整数").font(SettingsStyle.note).foregroundStyle(KP.muted)
                HStack {
                    Spacer()
                    Button("取消") { showCustom = false }.keyboardShortcut(.cancelAction)
                    Button("应用", action: apply).keyboardShortcut(.defaultAction)
                        .disabled(PreviewTiming.parse(input) == nil)
                }
            }.padding(16).frame(width: 220).background(KP.background)
        }
    }
    private func apply() {
        guard let value = PreviewTiming.parse(input) else { return }
        seconds = value
        showCustom = false
    }
}

private struct ExamplePreview: View {
    let prefs: Preferences

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        ZStack(alignment: prefs.previewOnLeft ? .bottomLeading : .bottomTrailing) {
            LinearGradient(colors: [Color(red: 0.67, green: 0.76, blue: 0.96),
                                    Color(red: 0.89, green: 0.94, blue: 1),
                                    Color(red: 0.65, green: 0.77, blue: 0.97)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(KP.accent).frame(width: 36, height: 5)
                ForEach([67.0, 57, 63, 29], id: \.self) { width in
                    Capsule().fill(KP.muted.opacity(0.29)).frame(width: width, height: 3)
                }
            }
            .padding(11).background(KP.background, in: RoundedRectangle(cornerRadius: 7))
            .shadow(color: .black.opacity(0.2), radius: 5, y: 3).padding(10)
        }.frame(width: 190, height: 119)
            .clipShape(shape).overlay(shape.strokeBorder(KP.line.opacity(0.4)))
            .accessibilityElement(children: .ignore).accessibilityLabel("悬浮预览位置示意图")
    }
}
