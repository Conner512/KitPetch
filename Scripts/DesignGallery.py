"""Build a standalone, offline gallery from the SwiftUI views rendered in LayoutTests."""
from pathlib import Path
from base64 import b64encode
from html import escape
from shutil import copyfile
import plistlib

root = Path(__file__).resolve().parents[1]
source = root / ".build/layout"
version = plistlib.loads((root / "Resources/Info.plist").read_bytes())["CFBundleShortVersionString"]
target = root / "docs/Previews" / version
target.mkdir(parents=True, exist_ok=True)
names = {"通用":"General", "截图":"Settings", "剪贴板":"ClipboardDefault", "快捷键":"Shortcuts",
         "灵动岛":"IslandSettings", "版本与更新":"Updates"}
groups = [
    ("灵动岛", [("音乐控制","ShelfMusic"), ("未在播放","ShelfStopped"),
              ("收起 · 空闲","ShelfIdle"), ("收起 · 播放中","ShelfFolded"), ("音乐与文件","ShelfCombined"),
              ("拖入文件","ShelfDrop"), ("文件托盘","ShelfFiles"),
              ("灵动岛设置","IslandSettings"), ("深色设置","IslandDark")]),
    ("取字与导出", [("屏幕取字","ScreenText"), ("图片取字","HistoryRecognition"),
                ("仅复制文字","HistoryRecognitionCompact"), ("收藏命名","HistoryTemplateName"),
                ("文字模板","HistoryTemplates"), ("体积上限","StillExportLimit")]),
    ("截图与录制", [("录制中","ActiveMask"), ("录制操作栏","RecordingControls"), ("录制选区","RecordingSelection"),
                 ("长图预览","ScrollPreview"), ("滚动选区","RegionPicker"), ("滚动进度","ScrollBars"),
                 ("工具栏","Palette"), ("深色","PaletteDark"), ("窄屏","PaletteCompact")]),
    ("图片编辑", [("不透明遮盖","EditorMaskSolid"), ("马赛克","EditorMaskMosaic"), ("模糊","EditorMaskBlur"),
               ("遮盖 · 小窗口","EditorMaskBlurCompact"), ("文字工具","EditorTextCompact"),
               ("标注工具","EditorArrow"), ("画布","Editor"), ("小窗口","EditorCompact"), ("完成编辑","EditorResult")]),
    ("设置", [("通用","General"), ("搜索","SettingsSearch"), ("截图与录制","Settings"), ("剪贴板","Clipboard"),
            ("快捷键","Shortcuts"), ("隐私与权限","Privacy"), ("版本与更新","Updates"),
            ("深色","Dark"), ("高对比度","ClipboardContrast"), ("紧凑布局","ClipboardCompact")]),
    ("剪贴板", [("混合内容","History"), ("录制文件","HistoryRecordings"), ("视频","HistoryVideos"), ("视频 · 深色","HistoryVideosDark"),
              ("窄屏","HistoryVideosNarrow"), ("最窄面板","HistoryVideosCompact"), ("文件","HistoryFiles"),
              ("深色历史","HistoryDark"), ("关闭记录","HistoryOff"), ("升降演示","Motion")]),
    ("视频与 GIF", [("裁剪与尺寸","RecordingCropDark"), ("时间轴","RecordingEditor"),
                 ("裁剪 · 浅色","RecordingCrop"), ("小窗口","RecordingCropCompact"),
                 ("预览 · 深色","RecordingEditorDark"), ("小窗口时间轴","RecordingEditorCompact")]),
    ("预览与贴图", [("录制","RecordingCards"), ("编辑中","MaskAndPreview"), ("叠放","StackProof"),
                 ("截图","CapturePreview"), ("悬停","CaptureHover"), ("复制失败","CaptureFailed")]),
    ("引导与提示", [("初始设置","Welcome"), ("深色","WelcomeDark"), ("帮助","SettingsHelp"),
                ("操作提示","HelpTips"), ("操作反馈","Feedback"), ("存储上限","StorageLimit"),
                ("权限说明","Recovery")])
]
# Only include the app's synthetic layout fixtures. Never pick up unrelated local files.
fixtures = {name for _, pages in groups for _, name in pages if name not in {"Motion", "ScreenText"}}
for file in source.glob("*.png"):
    name = names.get(file.stem, file.stem)
    if name in fixtures:
        copyfile(file, target / (name + ".png"))

# The 2× SwiftUI snapshots share one scale, even on narrow screens. Read
# the actual width from PNG IHDR so content changes don't stretch the pill.
def png_width(path):
    with path.open("rb") as image:
        image.seek(16)
        return int.from_bytes(image.read(4), "big")

island_widths = {name: png_width(target / (name + ".png")) for name in fixtures if name.startswith("Shelf")}
island_max = max(island_widths.values())

def uri(p):
    return "data:image/png;base64," + b64encode(p.read_bytes()).decode("ascii")

def radio(key, value, title, first):
    return ('<input type="radio" name="'+key+'" id="'+value+'"'+(' checked' if first else '')+
            '><label for="'+value+'">'+escape(title)+'</label>')

page = ['''<!DOCTYPE html>
<html lang="zh-Hans"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:">
<title>KitPetch · 功能预览与取字测试</title>
<style>
* {box-sizing:border-box}
html{color-scheme:light dark;--bg:#f6f7fb;--text:#171c2a;--muted:#585e72;--card:#fff;--chip:#e4eaf5;--blue:#066ce3}
body{margin:0;background:var(--bg);color:var(--text);font:14px -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif}
header{display:flex;align-items:center;gap:10px;padding:16px max(16px,4vw);border-bottom:1px solid #8795ad33;background:var(--card)}
strong{font-size:17px;letter-spacing:-.5px}small{font-size:13px;color:var(--muted)}
header small:last-child{margin-left:auto}
main{max-width:1620px;margin:24px auto 0;padding:0 clamp(12px,3.4vw,62px)}
.tabs{position:relative;display:flex;flex-wrap:wrap;gap:6px;justify-content:center;align-items:center}
input{position:absolute;opacity:0;pointer-events:none}
label{color:var(--muted);padding:9px 16px;cursor:pointer;user-select:none;border-radius:20px;line-height:1.25}
label:hover{background:var(--chip)}
input:checked+label{background:var(--blue);color:white}
input:focus-visible+label{outline:3px solid #5399ff77;outline-offset:3px}
section,figure{display:none;order:2;flex:0 0 100%;min-width:0}
input:checked+label+section,input:checked+label+figure{display:block}
section{margin-top:7px}.modes label{padding:7px 12px;font-size:13px}
.modes input:checked+label{background:var(--chip);color:var(--text);font-weight:600}
figure{margin:14px 0 0}
.stage.floating img{background:#f7f9ffe8}.stage.floating.dark img{background:#212839e8}
.stage{display:grid;place-items:center;padding:clamp(14px,3.2vw,45px);border-radius:25px;min-height:clamp(340px,57vh,650px);
background:radial-gradient(100% 85% at 90% 4%,#e6edff,transparent),linear-gradient(140deg,#a8c3f2,#e3ebff 39%,#bdcbff 75%,#a2b7e6)}
.dark{background:radial-gradient(100% 85% at 86% 0%,#3b4678,transparent),linear-gradient(135deg,#243253,#14172b)}
.stage img{display:block;width:auto;max-width:100%;max-height:83vh;height:auto;object-fit:contain;border-radius:15px;box-shadow:0 14px 35px -8px #10254b48,0 2px 6px #132f611a}
.stage.floating img{border-radius:21px}
figcaption{text-align:center;color:var(--muted);margin:16px 0 0}
footer{font-size:12px;text-align:center;color:var(--muted);line-height:1.7;margin:8px 0 24px}
@media(prefers-color-scheme:dark){html{--bg:#17191f;--card:#22252c;--chip:#333e53;--text:#f5f6fa;--muted:#b7bece}}
@media(max-width:650px){label{padding:8px}.tabs{gap:3px}.modes label{padding:6px 8px}.stage{border-radius:17px;padding:9px;min-height:250px}main{margin-top:14px}header small:last-child{font-size:12px}}
.motion{position:relative;display:flex;justify-content:center;align-items:flex-end;overflow:hidden;min-height:clamp(360px,60vh,720px);padding:90px 5% 0}
.motion img{background:#f8fbffe6;margin-bottom:clamp(28px,6vw,85px);transform:translateY(calc(100% + 128px));transition:transform .17s cubic-bezier(.333,0,.667,0)}
.motion label{position:absolute;z-index:1;top:24px;left:50%;transform:translateX(-50%);background:var(--blue);color:white;box-shadow:0 4px 12px #2849751c}
.motion input:checked~img{transform:translateY(0);transition:transform .235s cubic-bezier(.333,1,.667,1)}
.motion input:checked+label .up,.motion input:not(:checked)+label .down{display:none}
@media(prefers-reduced-motion:reduce){.motion img,.motion input:checked~img{transition:none}}
.stage.top{grid-template-columns:min(100%,544px);place-content:start center;align-items:start;
min-height:clamp(285px,44vh,460px);padding-top:4px;
background:linear-gradient(#27344d77,#26395880) top / 100% min(9.5vw,42px) no-repeat,
radial-gradient(90% 130% at 10% 0,#c4c8ef,transparent),linear-gradient(135deg,#9dbada,#cde4f1 54%,#83abd7)}
.stage.top img{border-radius:0;box-shadow:none;max-height:none;filter:drop-shadow(0 12px 15px #111b3066)}
.stage.top.compact img{filter:none}
.stage.limit img{width:min(100%,570px);padding:16px;background:#fafafa}
.sample{width:min(100%,680px);border-radius:22px;box-shadow:0 22px 55px #26397228;background:#fff;color:#161b25;padding:clamp(18px,4vw,42px)}
.sample h2{font-size:15px;font-weight:500;color:#59687a;margin:0 0 20px}
.sample kbd{font-size:16px;letter-spacing:2px;padding:5px 9px;border-radius:7px;background:#eef1f7;color:#182341}
.sample pre{white-space:pre-wrap;word-break:break-word;font:500 clamp(15px,3.3vw,28px)/1.65 Menlo,monospace;margin:0;padding:20px 0;border-block:1px solid #e6e9ef;user-select:none;-webkit-user-select:none}
.sample p{font-size:14px;line-height:1.7;margin:20px 0 0;color:#586576}
</style></head><body><header><strong>界面预览</strong><small>KitPetch '''+version+'''</small></header><main><div class="tabs">''']
for i,(group,pages) in enumerate(groups):
    key = "group"+str(i)
    page.append(radio("screens",key,group,i==0))
    page.append('<section><div class="tabs modes">')
    for j,(title,file) in enumerate(pages):
        page.append(radio(key,key+"-"+str(j),title,j==0))
        if file == 'ScreenText':
            page.append('<figure><div class="stage"><div class="sample"><h2>按 <kbd>⌥⇧T</kbd> 框选下方两行文字</h2>'
                        '<pre>连接失败：端口无响应\nERR_O0I1 — 192.0.2.17:443</pre>'
                        '<p>松开后到备忘录按 ⌘V，核对字母 O、数字 0、字母 I、数字 1 和换行。'
                        '再试一次，框选时按 Esc，应保留原来的剪贴板内容。</p></div></div>'
                        '<figcaption>使用已安装的 KitPetch 测试本机识别。此网页不读取剪贴板。</figcaption></figure>')
            continue
        if file == 'Motion':
            page.append('<figure><div class="stage floating motion"><input id="show" type="checkbox" checked>'
                        '<label for="show"><span class="up">呼出剪贴板</span><span class="down">收起剪贴板</span></label>'
                        '<img alt="剪贴板示例" src="'+uri(target/'History.png')+'"></div>'
                        '<figcaption>点按按钮体验升降。此处为网页动效示意，实际玻璃材质由 macOS 渲染。</figcaption></figure>')
            continue
        style = 'stage' + (' dark' if 'Dark' in file else '') + (' floating' if group in ('剪贴板','预览与贴图') else '')
        width = ''
        if file in island_widths:
            style += ' top'
            if file in {"ShelfIdle", "ShelfFolded", "ShelfCombined"}:
                style += ' compact'
            width = f' style="width:{island_widths[file] / island_max:.3%}"'
        if file == "StillExportLimit":
            style += ' limit'
        caption = {
          'IslandSettings':'在「设置 › 灵动岛」中分别开启文件托盘和 Apple Music 控制。',
          'IslandDark':'两项功能都关闭时，灵动岛会从主屏顶部隐藏。',
          'ShelfIdle':'指针移到主屏顶部中央时，胶囊轻轻浮起。点按展开，移开指针后自动收起。',
          'ShelfFolded':'收起后显示专辑封面和播放状态，点按展开音乐控制。',
          'ShelfCombined':'同时播放音乐和暂存文件时，点左侧封面打开音乐，点右侧文件数打开托盘。',
          'ShelfStopped':'没有播放曲目时，音乐控制显示空闲状态。',
          'ShelfDrop':'拖入文件时，灵动岛直接展开文件托盘。',
          'ShelfFiles':'点选文件，按 ⌘ 多选。拖到目标应用或复制文件名，移除条目保留原文件。',
          'ShelfMusic':'右上角切换音乐和文件托盘。曲目信息和封面为演示数据。',
          'HistoryRecognition':'图片下方可展开文字，点选后才会粘贴。直接按 ⌘V 仍会贴出图片。',
          'HistoryRecognitionCompact':'无法确认原输入框时，可主动复制文字，再切到目标位置粘贴。',
          'HistoryTemplateName':'在普通文本卡片点星标，输入名称并收藏。',
          'HistoryTemplates':'按名称或内容搜索。清空普通历史会保留文字收藏。',
          'StillExportLimit':'手动保存图片时可指定 MB 上限。默认不限，指定上限会另存副本。'
        }.get(file, group + ' · ' + title)
        page.append('<figure><div class="'+style+'"><img'+width+' alt="'+caption+'" src="'+uri(target/(file+'.png'))+'"></div><figcaption>'+caption+'</figcaption></figure>')
    page.append('</div></section>')
page.append('</div><footer>界面使用合成数据离屏渲染。设置窗口处于未激活状态，窗口按钮呈灰色。玻璃背景与阴影由 macOS 实时合成。<br>可切换上方标签查看不同状态，图片内的控件仅作展示。</footer></main></body></html>')
output = root / "dist" / ("KitPetch-"+version+"-UI.html")
output.parent.mkdir(exist_ok=True)
output.write_text("\n".join(page))
print(output.name, sum(len(x) for _,x in groups), 'views', output.stat().st_size, 'bytes')
