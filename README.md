# AirCap · 轻截

零第三方依赖的纯原生 **macOS 27**（Swift 6.4 / SwiftPM / Liquid Glass）截图、标注、桌面置顶贴图与离线识字翻译工具。

> **说明**：当前代码内 SwiftPM 包名与构建入口仍沿用 `PrismShot`（`Build/PrismShot.app`），后续可按需统一品牌更名。

## 核心能力

- **区域 / 窗口 / 全屏 / 延时截图**：Snipaste 式选区冻结、窗口悬停自动贴合、`10×` 像素放大镜取色（`#RRGGBB` / `rgb(...)`）、就地浮动工具条与静默二维码识别胶囊。
- **深度编辑器（Liquid Glass）**：原生 `.toolbar` 与 `38pt` Preview 风格属性条、任意工具点选/拖拽/8 向缩放、原位文字输入与彩色胶囊底衬、步骤编号、自适应高斯模糊、放大镜、聚光灯、裁剪/旋转、背景美化（2D 圆形色轮 + Hex + 同心圆角）。
- **独立识字与 Apple 本地翻译浮窗**：`⌃⌥⌘O` 或菜单栏/深度编辑器直达，纯离线 Apple Translation 引擎（支持中英互译与缺失语言包内联准备）。
- **桌面置顶悬浮贴图**：跨桌面、文件拖拽导出、悬停玻璃胶囊、滚轮缩放与透明度调节。

## 构建与测试

```bash
# 运行全部单元测试（6 个测试目标，51 项测试）
swift test

# 构建并签名 Release App（输出 Build/PrismShot.app）
./Scripts/build-app.sh
```

## 项目文档

- [功能状态与里程碑 (docs/STATUS.md)](docs/STATUS.md)
- [架构重构、性能优化与形式化不变量方案 (docs/ARCHITECTURE-REFACTOR-PLAN.md)](docs/ARCHITECTURE-REFACTOR-PLAN.md)
- [交接记录 (docs/HANDOVER.md)](docs/HANDOVER.md)
