# AirCap（轻截）产品与工程路线图

> 定稿日期：2026-12-03（融合「极简原生产品体验」与「工程确定性裁决」）

---

## 核心产品原则

1. **零伪自动原则**：宁可少一个自动，绝不做 15% 概率出错的自动；每项能力必须具备确定性边界、可测的性能预算与零意外副作用。
2. **统一载体，工作台零弹窗**：
   - 桌面级瞬时文本任务（划词右键翻译、截图识字、截图翻译）共用同一个极简浮动面板；
   - 深度编辑器内彻底消灭弹窗，文本能力通过互斥态实况文本 + 唯一右侧原生 Inspector 侧边栏原生融合。
3. **纯原生渐进隐私**：零第三方依赖，基于 `ScreenCaptureKit` / `VisionKit` / `Vision` / Apple `Translation` / `NSServices`；开箱即用无需辅助功能与第三方 API Key。

> **明确剔除的高风险/高心智负担特性**：
> - ❌ 松手后后台偷跑 OCR 并动态撑开主工具条（导致 200–600ms 延迟与布局跳动误触）；
> - ❌ 图上原位译文贴块覆盖（英文膨胀撞车、渐变背景狗皮膏药）；
> - ❌ 自动/半自动敏感信息打码 Auto-Redact（误打漏打需要人工逐个核对，心智成本高于直接手拉矩形打码）。

---

## 四阶段里程碑（M1 – M4）

### M1 · 筑基收口（先还技术债）
- **M1-1（本轮）**：
  - 极简浮窗重构（`QuickResultPanel` 单红灯 + `[ 识字 | 翻译 ]` 原生分段 + `0.6s` 防抖自动重译）；
  - 修复形式化审计发现的 **6 条隐式不变量反例**（锚边守恒、裁剪亚像素零漂移、WCAG AA 全色域对比度、裁剪同步背景参数、WYSIWYG 留白区命中裁剪、有界撤销栈与编号唯一递增）；
  - 编写 **10 组确定性随机属性测试（`SplitMix64`）** 构建回归安全网。
- **✅ M1-2（已完成）**：
  - **100× 渲染提速**：全局共享 Metal GPU `CIContext` + 模糊/Backdrop 离屏 `CGImage` LRU 缓存 + `CGContext.draw` 直绘 + 主色采样缓存 + `ScreenCaptureKit` 进程级排除与 35ms 快速截屏。
  - **体验微调**：Apple HIG 5 色默认色盘、精简栏开启色轮、双击复制限 `.select` 空态、修复 `62%` 首帧缩放。
- **✅ M1-3（已完成）**：
  - **架构瘦身与预热**：统一 `InlineTextSession`、`CanvasInteractionEngine`、`AnnotationAttributesBar`、`EditorStore` 样式事务，剥离 942 行 `*Verification.swift` 至独立 `AirCapVerify` 目标，修复 `PinnedImagePanel` 全屏空间置顶可见性（`.nonactivatingPanel`）；完成 **M1-3D**（`OCRService.prewarm()` 后台预热将首帧冷启动从 `13.99s` 降至 `92.2ms`、新增 `PerfMetrics` 耗时打点、提炼 `EditorView`/`EditorStore`/`CaptureSessionController`/`BackdropConfig` 公共辅助函数，生产 `Sources/` 共 **8,898 行**）。
  - **品牌统一**：工程、Bundle（`com.aircap.app.dev`）与产物（`Build/AirCap.app`）统一更名为 **AirCap（轻截）**。

### ✅ M2 · 消灭割裂（已完成）
- **M2-1**：深度编辑器**彻底去掉弹窗** → 上线互斥态原生 **`VisionKit` 实况文本**（图上直接划字复制/右键翻译）+ **唯一右侧原生 Inspector 侧边栏**（复用 `QuickResultCardsView` 统一承载识字 / 翻译）。
- **M2-2**：置顶贴图新增「实况选字 (`T`)」模式（右键翻译）+ 一键「回到深度编辑器 (`E`)」。
- **M2-3**：全系统零权限 **`NSServices` 右键「用轻截翻译」** + 菜单栏「翻译剪贴板」（共用 `QuickResultPanel`）。

### M3 · 精致手感与完整设置
- 触控板 **Haptics 微震反馈**（窗口吸附 / 100% 缩放 / 画布中线对齐）+ 画布中线轻磁吸（按 `⌘` 临时禁用）。
- 完整偏好设置：自定义热键与冲突检测、纯菜单栏隐藏 Dock 图标、开机自启、窗口去阴影开关、PNG/JPEG 导出与自动保存模板、可选辅助功能「一键全局划词快捷键」（带终端黑名单与多 UTI 剪贴板快照恢复）。

### M4 · 终极补完与发布
- 参数化非破坏性可重置裁剪、`⌘C`/`⌘V` & `Option+拖拽` 标注复制、零权限手动滚动长截图、正式签名与发布收口。
