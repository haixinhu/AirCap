# AirCap（轻截）开发与设计规范

本文件约束 `PrismShot` 工作区的所有代码与界面修改，改动前必须遵守：

## 1. Apple 原生与 SDK 先行
- 使用 Apple 框架能力（`VisionKit`、`Translation`、macOS 27 Toolbar / Glass 等）前，先检查本机 SDK `.swiftinterface`（`MacOSX*.sdk/System/Library/Frameworks/`）确认公开 API 与策略（如 `preferredStrategy: .highFidelity` 并提供回退），不臆测私有能力，不盲目手写替代原生控件。
- `NSToolbar` / SwiftUI 工具栏中，每个独立动作必须是独立项（使用 `ToolbarItemGroup` + `ToolbarSpacer`），禁止把多个按钮塞进单个 `ToolbarItem` 导致整个分组共享同一个 `.help` tooltip。
- 菜单快捷键使用原生 `keyEquivalent` + `keyEquivalentModifierMask`；`.bar` 辅助条按钮使用 `.buttonStyle(.accessoryBarAction).controlSize(.small)`，输入框使用 `.textFieldStyle(.roundedBorder).controlSize(.small)`；禁止在 `38pt` 辅助条里放 `.buttonStyle(.bordered)` 或默认大尺寸 `Slider`。

## 2. 全应用视觉语言统一（禁止零散补丁）
- **修改一处控制栏时，必须同步审计全部同类位置**（`EditorView`、`AnnotationAttributesBar`、`PinnedWindowManager`、`LiquidGlassStyles`、`InlineSelectionToolbar`），绝不留下前后两套交互/图标风格。
- **主工具栏与截图浮窗主条**：采用纯图标（SF Symbols + `.help` tooltip），保留全局唯一的实心亮蓝主 CTA（确认 `✓`）与单工具选中态；禁止直接套用 macOS 27 会变成纯蓝实心的 `.pickerStyle(.segmented)`。
- **次级 / 辅助属性条按参数语义严格分 5 类统一控件**：
  1. 实体视觉粗细/大小（形状线宽、编号直径）：3 档圆点 `LiquidGlassOptionStrip`。
  2. 连续感知强度/比例（模糊 `%`、放大镜倍率 `×`、聚光灯暗度 `%`、背景留白边距 `px`）：`LiquidGlassCompactSlider`（紧致滑块 + 等宽数值）。
  3. 精确离散值与可见状态下拉（画布缩放 `100% ▾`、文字字号 `24pt ▾`、翻译方向 `自动 ▾`）：统一使用紧致值下拉控件（`GlassValueMenu` / `.accessoryBarAction`）。
  4. 编号序号步进：轻量无框 `− 1 +`（`LiquidGlassCounterStepper`），禁止使用突兀的灰色系统 `NSStepper`。
  5. 布尔修饰 / 模式开关（文字 `底色`、放大镜 `边框`、文字智能 `翻译`）：统一使用单按钮点亮/熄灭式 `GlassActionPillButton`（图标 + 2 字标签；点亮 = 效果开启，熄灭 = 关闭）。

## 3. 在场直觉交互与渲染质量
- **文字识别与翻译一体化且直接作用于原图本身**：选区浮窗（`InlineSelectionToolbar`）与深度编辑器主工具栏仅设 1 个统一的文字入口（`text.viewfinder`），点开默认进入「原文（实况选字）」态且**不退出当前选区上下文**；下方辅助栏共用同一套 `ImageIntelligenceActionBar`：左侧 1 个点亮/熄灭的 `翻译` 开关（点亮即译文覆盖，再点熄灭即原文实况选字），译文态展示可见翻译方向下拉（`自动 ▾` / `英→中 ▾` / `中→英 ▾`）与单义复制动作（`复制全文` / `复制译文`，不再另设冗余的 `eye` 原文按钮或 `复制译图` 按钮，`✓` / `⌘C` / 保存 / 置顶严格所见即所得）。
- 截屏选区进入标注态后，在**「选择」工具且标注数为 0、未处于文字/翻译模式**时保持选区可拖拽平移、边角缩放及方向键微调，落笔首条标注后才锁定选区；标注图形描边与悬浮阴影须内缩避开深浅背景 `0.5px` 边缘溢色。

## 4. 验证与清洁收尾门禁
- 涉及任何 SwiftUI 布局、`NSWindow`/`NSPanel` 层级或 `CoreGraphics`/`AppKit` 绘制的改动，交付前**必须生成真实像素渲染图并亲自读图检查**，确认无透字、无裁切、无错位、无 `>>` 溢出且所有 `toolTip` 独立准确；临时脚本与预览图验证完毕立即删除。
- `Scripts/verify-*.sh` 会以 `--verify` 参数重新打包 `Build/AirCap.app`：跑完验收脚本后**必须再运行一次纯净 `./Scripts/build-app.sh`（不带 `--verify`）**，并用 `codesign --verify --deep --strict Build/AirCap.app` 验证。
