---
name: macos-ui-visual-verify
description: >-
  Run macOS 27 SwiftPM UI offscreen visual inspection, NSToolbar tooltip/overflow
  verification, and clean production build checks for AirCap (PrismShot).
  Use after any SwiftUI layout, AppKit NSPanel, or CoreGraphics rendering edit.
---

# macOS 27 UI 视觉检查与验证流程

在 `PrismShot/` 下修改界面、标注渲染、工具栏或原图翻译覆盖后，按以下顺序完成像素级自查与全量验证。

## 步骤

1. **运行单元测试（需 `BypassSandbox: true`，避免 SwiftPM 嵌套沙盒限制）**
   ```bash
   swift test --package-path PrismShot
   ```
   确认全部测试通过后再做构建或截图。

2. **离屏视觉与工具栏结构检查（临时脚本放 Conversation `scratch/`）**
   - 直接链接已编译的 Debug 产物，避免污染仓库源码或 `Tests/`：
     ```bash
     swiftc -parse-as-library -target arm64-apple-macosx27.0 \
       -I PrismShot/.build/out/Products/Debug \
       -I PrismShot/.build/out/Intermediates.noindex/GeneratedModuleMaps \
       <scratch>/verify_ui.swift \
       PrismShot/.build/out/Products/Debug/{CoreFoundationKit,CaptureKitEngine,VisionIntelKit,TranslationKit,OutputAndCloudKit,ImageProcessingKit,AnnotationEditorKit,AirCapCore}.o \
       -o <scratch>/verify_ui && <scratch>/verify_ui
     ```
   - 核查清单：
     - **窗口工具栏**：分别在最小宽度（`940pt`）和常规宽度（`1080pt`）检查 `toolbar.items.count == toolbar.visibleItems?.count`（无 `>>` 折叠），遍历打印所有项确认每项 `toolTip` 独立且准确。
     - **浅色 + 深色图形渲染**：覆盖浅底、深底与线性渐变底，使用 `read_file` 查看导出的 PNG，检查是否存在透字残影、字符基线/下行字母裁切、边框 `0.5px` 溢色或控件遮挡。
     - **二级栏与悬浮条**：检查全纯图标一致性、滑块 `.controlSize(.small)` 垂直居中与多语言按钮宽度适配。
   - **检查通过后立即清理 `<scratch>/` 中的临时源码、二进制与 PNG。**

3. **端到端验证与纯净生产包收尾**
   - 两个端到端验收脚本之间保留 `sleep 1` 防止进程退出竞争：
     ```bash
     cd PrismShot
     ./Scripts/verify-phaseb.sh
     sleep 1
     ./Scripts/verify-intelligence.sh
     ```
   - `verify-*.sh` 会把测试产物写入 `Build/AirCap.app`，最后**必须重建干净生产包并校验签名**：
     ```bash
     ./Scripts/build-app.sh
     codesign --verify --deep --strict Build/AirCap.app
     git status --short
     ```
