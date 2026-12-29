import AppKit
import SwiftUI
import ServiceManagement
import ApplicationServices

enum PermissionLabels {
    static var screen: String {
        if #available(macOS 15, *) { return "录屏与系统录音" }
        return "屏幕录制"
    }

    static var directPaste: String {
        if #available(macOS 27, *) { return "设备控制和数据访问" }
        return "辅助功能"
    }
}

enum SettingsSection: String, CaseIterable {
    case general = "通用", screenshot = "截图", clipboard = "剪贴板", island = "灵动岛"
    case assistant = "助手", menuBar = "菜单栏", hotkeys = "快捷键", privacy = "隐私与权限", updates = "版本与更新"
    var title: String {
        switch self {
        case .screenshot: "截图与录制"
        case .menuBar: menuText("menuBar")
        default: rawValue
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .screenshot: "viewfinder"
        case .clipboard: "doc.on.clipboard"
        case .island: "menubar.rectangle"
        case .assistant: "circle.circle"
        case .menuBar: "menubar.arrow.up.rectangle"
        case .hotkeys: "keyboard"
        case .privacy: "hand.raised"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }
    var subtitle: String {
        switch self {
        case .general: "调整外观、登录启动和常用操作"
        case .screenshot: "设置截图预览、图片格式和录屏保存位置"
        case .clipboard: "管理历史记录、粘贴方式和本地存储"
        case .island: "管理文件托盘和播放控制，选择跟随系统或仅显示 Apple Music"
        case .assistant: "显示桌面圆点，设置快捷菜单、顺序和再次展开时的层级"
        case .menuBar: menuText("subtitle")
        case .hotkeys: "自定义截图、录屏、历史面板和纯文本粘贴的组合键"
        case .privacy: "检查系统权限，选择不记录复制内容的应用"
        case .updates: "设置自动检查时间，选择是否接收 Beta 版本"
        }
    }
}

extension AppController {
    func selectSettingsPane(_ tab: SettingsSection) {
        keys.cancelRecording()
        settings?.makeFirstResponder(nil)
        settingsSearch = ""
        section = tab
    }

    func showSettings(_ section: SettingsSection? = nil) {
        cancelReopen()
        guard !isCapturing && !capturePalette.isVisible && !screenText.active else { return }
        presentationSession?.hud.usePointer()
        guard prefs.onboarded else { showWelcome(); return }
        closeHistory()
        if let section { selectSettingsPane(section) }
        if settings == nil {
            let size = SettingsStyle.defaultSize
            let w = mainWindow(title: self.section.title, width: size.width, height: size.height,
                               minimum: SettingsStyle.minimumSize)
            w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .auxiliary]
            let host = NSHostingView(rootView: SettingsView(controller: self))
            host.sizingOptions = []
            w.contentView = host
            SettingsTitlebar().install(on: w, controller: self)
            // Measure after AppKit has installed its toolbar. It can differ
            // in height with OS version, button size and accessibility settings.
            if let visible = screen?.visibleFrame {
                w.setFrame(SettingsStyle.frame(content: size, in: visible, window: w), display: false)
            } else {
                w.setContentSize(size)
            }
            settings = w
        }
        guard let settings else { return }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if settings.isMiniaturized { settings.deminiaturize(nil) }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        settings.makeKeyAndOrderFront(nil)
        // Activation can be deferred for an accessory app. Raise just this
        // window at its existing level, without making it always-on-top.
        settings.orderFrontRegardless()
        settings.attachedSheet?.makeKeyAndOrderFront(nil)
    }

    func showWelcome() {
        if let welcome { focus(welcome); return }
        let size = WelcomeView.preferredSize
        let w = mainWindow(title: "选择初始设置", width: size.width, height: size.height)
        w.titlebarSeparatorStyle = .none
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        let host = NSHostingView(rootView: WelcomeView { [weak self] history, login in
            guard let self else { return }
            self.prefs.completeOnboarding(history: history)
            self.welcome?.close()
            self.start()
            if login { self.setLogin(true) }
            self.toast("已就绪，按 \(self.keys.label(.allInOne)) 打开截图工具栏")
        })
        host.sizingOptions = []
        w.contentView = host
        welcome = w
        focus(w)
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            inform("未能更新登录项", "请把 KitPetch 放在“应用程序”文件夹后重试，并在系统设置的登录项中检查授权。")
        }
    }

    func requestAccessibility() {
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            if !AXIsProcessTrustedWithOptions(options as CFDictionary) { privacyPane("Privacy_Accessibility") }
        } else if !CGPreflightPostEventAccess(), !CGRequestPostEventAccess() {
            privacyPane("Privacy_Accessibility")
        }
    }

    func privacyPane(_ item: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + item),
              NSWorkspace.shared.open(url) else {
            let label = switch item {
            case "Privacy_ScreenCapture": PermissionLabels.screen
            case "Privacy_Automation": "自动化"
            default: PermissionLabels.directPaste
            }
            inform("请手动打开系统设置", "在“隐私与安全 › \(label)”中允许 KitPetch，然后返回并刷新状态。")
            return
        }
    }

    func requestScreen() {
        if !CGPreflightScreenCaptureAccess(), !CGRequestScreenCaptureAccess() { privacyPane("Privacy_ScreenCapture") }
    }

    func recoverPermission(_ service: PermissionRecovery) async {
        let label = service == .screen ? PermissionLabels.screen : PermissionLabels.directPaste
        let result = await service.recover {
            inform("重新申请“\(label)”权限？",
                   "仅重置当前用户为 KitPetch 保存的这一项授权，同一应用的旧版也会受影响。请先保存未完成的编辑。重置后请在系统设置中允许当前版本，可能需要退出并重新打开 KitPetch。",
                   button: "重置并重新申请", secondary: "取消", destructive: true)
        }
        switch result {
        case .unchanged: return
        case .reset:
            if service == .screen { requestScreen() } else { requestAccessibility() }
        case .failed:
            if inform("请手动更新“\(label)”权限",
                      "未能重置。请在“系统设置 › 隐私与安全 › \(label)”中选中旧的 KitPetch，点“−”移除，再点“＋”添加“应用程序”中的新版并允许。完成后退出并重新打开 KitPetch。",
                      button: "打开系统设置", secondary: "取消") {
                privacyPane(service == .screen ? "Privacy_ScreenCapture" : "Privacy_Accessibility")
            }
        }
    }

    func pickFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.directoryURL = prefs.directory
        picker.prompt = "选取"
        guard runModal({ picker.runModal() }) == .OK, let url = picker.url else { return }
        prefs.folder = url.path
    }

    func addExclusion() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.prompt = "排除此应用"
        picker.allowsMultipleSelection = true
        guard runModal({ picker.runModal() }) == .OK else { return }
        addExclusions(from: picker.urls)
    }

    func addExclusions(from urls: [URL]) {
        var excluded = prefs.excluded
        for url in urls {
            guard url.isFileURL, url.pathExtension.lowercased() == "app",
                  let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty else { continue }
            preferredExclusionURLs[id.lowercased()] = url
            if !excluded.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
                excluded.insert(id)
            }
        }
        prefs.excluded = excluded
    }

    func removeExclusion(_ id: String) {
        preferredExclusionURLs.removeValue(forKey: id.lowercased())
        prefs.excluded = prefs.excluded.filter { $0.caseInsensitiveCompare(id) != .orderedSame }
        // Remove metadata created by 0.1.3–0.1.4 when its rule is removed.
        defaults.removeObject(forKey: "exclusionDisplay.v1." + id.lowercased())
    }

    func changeRetention(days: Int, confirm: ((String, String) -> Bool)? = nil) {
        let initial = prefs
        var choice = initial
        choice.setRetention(days: days)
        guard choice.days != initial.days else { return }
        let shorter = choice.days > 0 && (initial.days == 0 || choice.days < initial.days)
        let count = shorter ? store.expiringCount(days: choice.days) : 0
        if count > 0 {
            let title = "缩短保留时间？"
            let message = "只保留最近 \(choice.days) 天。将立即删除 \(count) 条较早的记录及其缩略图和录制副本，无法恢复。"
            let approved = confirm?(title, message) ?? inform(title, message, button: "确认更改",
                                                              secondary: "取消", destructive: true)
            guard approved, prefs == initial, count == store.expiringCount(days: choice.days) else { return }
        }
        guard store.configure(days: choice.days) else { return }
        prefs = choice
        refreshPanel()
    }

    @discardableResult
    func changeStorageLimit(mb: Int, confirm: ((String, String) -> Bool)? = nil) -> Bool {
        guard HistoryStore.validLimitMB.contains(mb) else { return false }
        if mb == prefs.storageLimitMB { return true }
        guard let plan = store.previewStorageLimit(mb: mb) else { return false }
        if plan.removalCount > 0 {
            let title = "更改存储上限？"
            let message = "改为 \(StorageInput.label(mb)) 后，将删除 \(plan.removalCount) 条历史记录及其录制副本。先清除已过期或单条过大的内容，再从最早的记录开始清理。删除后无法恢复。"
            let accepted = confirm?(title, message) ?? inform(title, message, button: "删除并应用",
                                                               secondary: "取消", destructive: true)
            guard accepted else { return false }
        }
        var proposed = prefs
        proposed.storageLimitMB = mb
        guard confirmComparisonLimit(proposed), store.applyStorageLimit(plan) else { return false }
        prefs.storageLimitMB = mb
        validateOpenRecords()
        refreshPanel()
        return true
    }

    func clearHistory() {
        let a = NSAlert()
        a.messageText = "清空剪贴板历史？"
        a.informativeText = "将删除全部本机历史、缩略图和尚未另存的录制副本，关联的编辑会话也会关闭。文字收藏、已保存的文件和置顶贴图不受影响。此操作无法撤销。"
        let option = NSButton(checkboxWithTitle: "同时清空当前系统剪贴板", target: nil, action: nil)
        option.sizeToFit()
        a.accessoryView = option
        a.addButton(withTitle: "取消").keyEquivalent = "\r"
        a.addButton(withTitle: "清空历史记录").hasDestructiveAction = true
        guard runModal({ a.runModal() }) == .alertSecondButtonReturn else { return }
        if option.state == .on { clipboard.clear() } else { clipboard.discardPendingCopy() }
        if store.clear() {
            imageText.reset()
            panels.removeInvalidPreviews { _ in false }
            toast("历史已清空")
        }
    }
}
