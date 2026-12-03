# 功能状态

## 当前阶段

已完成 **M2 · 消灭割裂（深度编辑器互斥态 `VisionKit` 实况文本 + 苹果翻译风格无边框 `QuickResultPanel` + `⌃⌥⌘T` 直达截图翻译 + 置顶贴图 3 键胶囊与实况选字描边）**。当前版本 0.9.2（Build 12）。

## 已完成

### 菜单栏、热键与交互主链路

- 纯菜单栏常驻入口，启动不再弹出笨重主控制台窗口；菜单项含区域截图、截图识字/翻译、全屏截图、窗口截图、重复上次区域、延时截图（3/5/10 秒子菜单）、打开深度编辑器、屏幕录制设置与退出。
- 双组 Carbon 零权限全局热键：区域截图（`⌃⌥⌘P`）、截图识字/翻译（`⌃⌥⌘O`）。
- Snipaste 式区域截图：冻结多屏画面、悬停自动高亮贴合窗口（单击即选窗口）、`10×` 像素放大镜（按 `C` 立即复制 `#RRGGBB` / `rgb(...)` 色值、按 `Tab` 切换格式）、`WASD` 1px 微调、`Shift` 正方形。
- 选区就地浮动工具条：松手不跳转，直接在选区下方/上方停靠紧凑工具条，就地支持矩形、椭圆、箭头、编号 ①②③、文字、画笔、柔和模糊打码、撤销、置顶、保存、双击/`Enter` 复制关闭，以及「更多…」无损带入深度编辑器。
- 静默自动二维码胶囊：选区确定后后台异步扫描，有二维码时自动在浮动条旁显示复制/打开胶囊（仅放行 HTTP/HTTPS），无二维码零打扰。

### 深度编辑器与美化（macOS 27 Liquid Glass）

- 原生 `.toolbar` 顶部栏（Undo/Redo、绘图/效果/裁剪/旋转/背景分组、**直达「识字」与「翻译」双按钮**、置顶/保存/复制）+ 全宽 `38pt` Preview 风格通栏属性条（左下实时导出像素尺寸、居中工具/背景属性、右下 `96% ⌄` 自定义缩放弹窗 + `⌘=`/`⌘-`/`⌘0`/`⌘1` + `ZoomableScrollView` 双指捏合缩放）。
- 随心交互：任意工具下点击已有标注边框/主体直接选中移动（含编号点选不重复放置、按住拖拽调大小）、拖动 8 向控制柄或箭头端点调整、文字工具单击画布直接出现带内边距的原位输入框（支持 `[ A | [A] ]` 纯字/底衬与 `16/24/36` 实时联动）、`Delete` 删除。
- 内联自然色盘与 2D 圆形色轮：替换系统 `NSColorPanel` 弹窗，支持精选色点 + 2D 圆形色轮 + 可编辑 `#RRGGBB` Hex 输入。
- 特色标注与裁剪：步骤编号（1–99 自定义递增，自动高对比度深/浅文字防隐身）、自适应高斯模糊打码（防黑边）、放大镜特写（2×/3×）、文字彩色胶囊底衬、聚光灯（1–9 调暗度）、精确 Liang-Barsky 裁剪与 90° 旋转、Undo/Redo。
- 背景美化（Backdrop）：5 款高区分度预设 + 单色智能防丑自选配色 + 按图幅自适应比例留白，统一同心外圆角与悬浮投影。

### 类 Bob 独立识字与原地翻译浮窗

- 快捷键（`⌃⌥⌘O`）/菜单栏（独立「截图识字」与「截图翻译」）框选后直接在选区下方/上方弹出毛玻璃轻量浮窗，彻底脱离编辑器；深度编辑器内亦可直接触发。
- 默认展示可编辑 OCR 原文，支持「合并换行」「复制」「钉住」；点击「翻译（`⌘T`）」或直接「截图翻译」展示 Apple 本地离线译文（自动/英→中/中→英方向、中英混排分段、缺系统语言包内联准备并重试），支持随时微调原文重译。

### 截图、置顶与输出基线

- 全屏截图、窗口截图（Z-Order 悬停）、重复上次区域、延时截图（3/5/10 秒）；关闭编辑器或完成复制/保存/置顶后点击 Dock 图标自动开启新截图。
- PNG/TIFF 剪贴板复制、PNG 保存面板与原子写入。
- 截图置顶悬浮窗：跨桌面、拖拽（含文件拖出到外部应用）、悬停 Liquid Glass 复制/关闭胶囊、双击关闭、右键菜单、20%–400% 滚轮缩放、1–9 透明度、半透明去阴影、`Esc`/`⌘W`/`⌘C`/`⌘S`。

### 质量与验证基线

- `swift test`：6 个测试目标共 **66 项单元测试**（含 **10 组 `SplitMix64` 确定性随机属性测试** + **GPU/缓存像素一致性测试** + **OCR 启动预热、Live Text 缓存、置顶实况选字与性能打点测试**）全通过；`Scripts/build-app.sh` 与 `codesign` 签名校验通过；`verify-phaseb.sh`、`verify-intelligence.sh`、`verify-advanced-editor.sh`、`verify-pin.sh` 全部通过。

## 下一步计划（详见 [PRODUCT-ROADMAP.md](file:///Users/huhaixin/Downloads/macOS%2027%20原生截图应用调研/PrismShot/docs/PRODUCT-ROADMAP.md)）

- **M1 · 筑基收口（✅ 已全部完成）**（详见 [ARCHITECTURE-REFACTOR-PLAN.md](file:///Users/huhaixin/Downloads/macOS%2027%20原生截图应用调研/PrismShot/docs/ARCHITECTURE-REFACTOR-PLAN.md)）：
  - ✅ **M1-1**：`QuickResultPanel` 极简原生浮窗重构（单红灯 + `[ 识字 | 翻译 ]` 分段 + `0.6s` 防抖自动重译）+ 修复 6 条隐式不变量反例 + 10 组随机属性测试。
  - ✅ **M1-2**：100× 渲染提速（Metal GPU 共享 `CIContext`、模糊与 Backdrop 离屏 `CGImage` LRU 缓存、直绘 `CGImage`、主色采样缓存、`ScreenCaptureKit` 进程级排除与 35ms 快速截屏）+ Apple HIG 5 色色盘 + 精简栏色轮 + 修复 `62%` 首帧缩放。
  - ✅ **M1-3**：统一 `InlineTextSession`、`CanvasInteractionEngine`、`AnnotationAttributesBar` 与 `EditorStore` 样式事务，剥离 942 行 `*Verification.swift` 至独立 `AirCapVerify` 目标，修复全屏空间置顶 `PinnedImagePanel` `.nonactivatingPanel` 可见性；完成 **M1-3D**（`OCRService.prewarm()` 后台预热将首次 OCR 从 `13.99s` 降至 `92.2ms`、新增 `PerfMetrics` 耗时打点、提炼公共辅助函数），并完成 **AirCap（轻截）** 品牌与 `com.aircap.app.dev` 统一更名。
- **M2 · 消灭割裂（✅ 已全部完成）**：
  - ✅ **M2-1**：[LiveTextService.swift](file:///Users/huhaixin/Downloads/macOS%2027%20原生截图应用调研/PrismShot/Sources/VisionIntelKit/LiveTextService.swift) + 深度编辑器互斥态 `VisionKit` 实况文本（零侧栏、零弹窗，`38pt` 属性条提供「提取全文 / 翻译全文 / 翻译所选」，完成复制/保存/置顶自动非破坏性收起编辑器窗口）；生产 `Sources/` 共 **9,435 行**。
  - ✅ **M2-2**：置顶贴图精简为 3 键胶囊（`选字 T` + `复制`只读不销毁 + `关闭`），实况选字态亮起强调色描边，右键支持「翻译图片」。
  - ✅ **M2-3**：全 App 唯一的一套苹果翻译风格无边框 `QuickResultPanel` 浮窗（蓝字译文 + `拷贝译文`），新增全局热键 `⌃⌥⌘T` 直达截图翻译与选区浮条 `text.viewfinder` 识字入口；剔除编辑器侧栏、贴图回编辑、`NSServices` 与翻译剪贴板。
- **阶段 C**：偏好设置（自定义热键与系统冲突检测、纯菜单栏隐藏 Dock 图标、开机自启、窗口去阴影开关、JPEG 导出、自定义自动保存目录与文件名模板）、参数化非破坏性可重置裁剪、标注复制粘贴（`⌘C`/`⌘V`、`Option+拖拽`）。
- **阶段 D**：手动滚动长截图（零辅助功能权限）与全量真机授权/发布收口。
