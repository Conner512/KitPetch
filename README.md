# KitPetch

KitPetch 是一款 macOS 菜单栏工具。用它截取窗口和长图、标注图片、录制 GIF 或视频、查找最近复制的内容。所有本地功能均免费开放，无需账号。

**[下载 0.6.0 测试版](https://github.com/Conner512/KitPetch/releases/tag/v0.6.0)** · [发布记录](https://github.com/Conner512/KitPetch/releases) · [反馈问题](https://github.com/Conner512/KitPetch/issues)

> 适用于 Apple 芯片和 macOS 14 及以上版本。本测试版使用本机自签名，未经 Apple 公证，macOS 可能阻止首次打开。请从项目发布页获取安装包，或自行构建。

## 安装与更新

1. 退出旧版，打开 DMG，将 KitPetch 拖入「应用程序」并从那里启动。0.5.1 及更早版本需要手动升级一次。
2. 首次使用时选择是否记录剪贴板历史。截图或录制需要屏幕录制权限。自动滚动、直接粘贴可能需要辅助功能或设备控制权限。
3. 从 0.6.0 开始，应用运行期间默认每天检查一次更新。发现新版后，菜单栏图标右上角出现红点。点开菜单中的「发现新版本…」可查看说明并确认安装。
4. 在「设置 › 版本与更新」中可以立即检查，或关闭自动检查。安装前请先保存未完成的编辑，结束录制并处理悬浮预览。

## 图片编辑

点击截图预览进入编辑器。把指针移到已有标注，看到手形即可拖动。拖空心框的边线可移动整个框，拖圆形控制点可缩放。松手后仍可使用原来的工具继续绘制。在已有标注上按住 ⌥ 拖动可叠加新内容。

![矩形选中轮廓与控制点](docs/Previews/0.6.0/EditorSelection.png)

用文字工具在画布上直接输入，双击已有文字可重新编辑。每段文字都可以单独打开「边框」，复制和导出时会保留外框。临时的选择轮廓和控制点不会出现在成品中。

![文字边框开关](docs/Previews/0.6.0/EditorWithBorderLive.png)

## 常用功能

| 操作 | 默认快捷键 |
| --- | --- |
| 截图工具栏、滚动截图、GIF 与视频录制 | ⌥⇧S |
| 区域、窗口、全屏截图 | ⌥⇧A、⌥⇧W、⌥⇧F |
| 屏幕取字 | ⌥⇧T |
| 剪贴板历史 | ⌥⇧V |
| 粘贴为纯文本 | ⌘⇧V |

窗口截图可自动带上桌面壁纸，按住 ⇧ 点击窗口可临时取消背景。灵动岛支持暂存文件和控制播放。快捷键、截图对照、悬浮预览和应用排除均可在设置中调整。

## 数据与隐私

- 剪贴板历史存放在本机的 `~/Library/Application Support/KitPetch`，默认保留 30 天。可暂停、排除应用和清空历史。本机数据库未额外加密。
- 截图对照单独保存编辑前的原图。清空剪贴板、事后打码不会删除这些原图。处理敏感画面前，可在「截图与录制」中关闭截图对照、自动复制和自动保存。
- 检查更新会连接 GitHub 读取签名的版本清单。下载后，Sparkle 在解压前验证更新签名。更新请求不上传截图、剪贴板、文件或播放记录。专辑封面仍只从本机获取。

## 开发

在 Mac 上使用 Xcode 命令行工具、Swift 和 Python 3。当前测试环境为 macOS 27.3、Swift 6.4.4。首次运行脚本会下载并校验 [Sparkle 2.11.0](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.0)。

```sh
./Scripts/test.sh
./Scripts/test.sh -c release
```

本地开发打包可使用钥匙串中自己的代码签名身份。将下方的名称替换为本机证书名称。

```sh
KITPETCH_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" ./Scripts/build.sh --dmg
```

产物位于 `dist/`。源码构建者若自行分发，请设置独立的 Bundle ID、更新地址和 Sparkle 公钥，或在构建前停用更新。请勿提交签名私钥、钥匙串或本地构建目录。

## 许可

KitPetch 使用 [MIT License](LICENSE)。Sparkle 及其所含组件遵循各自的许可，随应用附在 `Contents/Resources/Sparkle-LICENSE.txt`。
