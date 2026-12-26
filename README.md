# AirCap · 轻截

零第三方依赖的原生 macOS 27（Swift 6.4 / SwiftPM / Metal / Liquid Glass）截图、标注、置顶贴图、滚动长截图、离线 OCR/原图翻译与端到端 HDR 管线应用。

## 核心功能

- **多模式截图与取色**：区域截图、窗口截图、全屏截图、延时倒计时截图（全局 `Esc` 安全取消）、屏幕像素取色（HEX / RGB 快捷切换与复制）。
- **截图即标注 & 深度编辑器**：框选后原地完成矩形、椭圆、箭头（直线/曲线）、步骤编号、自由画笔（停留吸附直线）、荧光笔、文本原位编辑、零泄漏脱敏打码、放大镜、聚光灯、裁剪、90° 旋转与双层画布渲染。
- **美观背景（Backdrop）**：内置多套渐变/光晕预设及智能配图取色，Metal 加速合成（含 SDR 与 HDR Float16 管线）。
- **置顶贴图窗口（Pinned）**：跨桌面常驻、缩放与透明度控制、原生 Live Text 交互、置顶窗内复制与快捷键操作。
- **滚动长截图**：实时配准拼接、基于 `StripDiskStagingBuffer` 的 AES-GCM 加密磁盘分片缓冲（40–60 MiB 内存水位上限、独立串行写线程）与恒定内存流式 PNG 导出。
- **离线 OCR & 原图覆盖翻译**：本地 Vision 文本识别（OOD 图标去噪与分栏排序）、静默截图识字（QuickOCR）、Apple Translation 离线双向翻译与原图无痕覆盖/悬停对照。
- **端到端 HDR 管线**：macOS EDR 实时采集、Float16 扩展线性 Display P3 渲染、编辑画布与置顶窗 EDR 显示（支持 HDR/SDR 预览切换）、ISO 21496-1 Gain Map HEIC/JPEG 导出、16-bit PQ PNG 无损导出及 SDR 剪贴板兼容回退。

## 快速编译与安装（源码自编译）

环境要求：macOS 27.0+（Apple Silicon）、Xcode 27 / Command Line Tools（Swift 6.4+）。

```bash
git clone https://github.com/haixinhu/AirCap.git
cd AirCap
./Scripts/build-app.sh
cp -R Build/AirCap.app /Applications/
open /Applications/AirCap.app
```

- **签名说明**：若本机存在 `Apple Development` 证书，脚本会自动启用 Hardened Runtime 与时间戳签名；若没有开发者证书，会自动回退至本地 ad-hoc 签名（`-`）并完成 `--deep --strict` 校验，也可通过 `SIGN_IDENTITY=- ./Scripts/build-app.sh` 显式指定。
- **首次启动与权限**：AirCap 默认常驻顶部菜单栏。首次截图时请按引导在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中开启 `AirCap`；若自行重新编译覆盖后仍提示无权限，请在列表中先移除旧条目或关闭开关后再重新开启。

## 快捷键速查

### 全局快捷键

可在「设置 → 快捷键」中自定义、清空或恢复默认，支持应用内重复检测、系统常用/保留快捷键拦截（如 `⌘Q` / `⌘W` / `⌘Space` / `⌘Tab` / `⌃Space` / `⌃⌘Q` / `⌥⌘Esc`）与系统实时占用探测：

| 功能 | 默认快捷键 |
| --- | --- |
| 区域截图（含原地标注） | `⌃⌥⌘P` |
| 截图识字（QuickOCR） | `⌃⌥⌘O` |
| 截图翻译（原图覆盖） | `⌃⌥⌘T` |
| 滚动长截图 | `⌃⌥⌘L` |
| 全屏截图 / 窗口截图 | 可在设置中绑定 |

### 标注与编辑单键快捷键

| 按键 | 工具 / 操作 | 适用范围 |
| --- | --- | --- |
| `V` | 选择 | 框选标注 / 深度编辑器 |
| `A` | 箭头 | 框选标注 / 深度编辑器 |
| `R` | 矩形 | 框选标注 / 深度编辑器 |
| `O`（兼容 `E`） | 椭圆 | 框选标注 / 深度编辑器 |
| `T` | 文字 | 框选标注 / 深度编辑器 |
| `N` | 编号 | 框选标注 / 深度编辑器 |
| `H` | 高亮 | 框选标注 / 深度编辑器 |
| `D` | 画笔 | 框选标注 / 深度编辑器 |
| `B`（兼容 `P`） | 打码 | 框选标注 / 深度编辑器 |
| `M` / `S` / `C` | 放大镜 / 聚光灯 / 裁剪 | 仅深度编辑器 |
| `Enter` | 应用裁剪 / 复制截图 | 裁剪或框选确认 |
| `Esc` | 取消当前操作 | 通用 |
| `Delete` | 删除选中标注 | 框选标注 / 深度编辑器 |
| `⌘D` | 复制选中标注 | 框选标注 / 深度编辑器 |
| `⌘Z` / `⇧⌘Z` | 撤销 / 重做 | 框选标注 / 深度编辑器 |
| `方向键` / `⇧方向键` | 微调 1 / 10 pt | 选中标注时 |
| `⌘C` / `⌘S` | 复制 / 保存 | 深度编辑器 |

## 模块架构

工程配置见 [Package.swift](Package.swift)，按职责划分为 10 个原生 SwiftPM 目标：

- [Sources/CoreFoundationKit](Sources/CoreFoundationKit)：HDR 契约、色域与并行内存工具、`CaptureSessionContext`、安全书签、采样与几何基础。
- [Sources/CaptureKitEngine](Sources/CaptureKitEngine)：ScreenCaptureKit 采集、滚动帧环、全局 `Esc` 监护与延时截图协调器。
- [Sources/ImageProcessingKit](Sources/ImageProcessingKit)：Metal 计算管线、HDR 峰值检测与色调映射、Backdrop 渲染器、滚动配准拼接、AES-GCM 加密磁盘分片与并行流式 PNG 编码器。
- [Sources/AnnotationEditorKit](Sources/AnnotationEditorKit)：不可变标注文档模型、几何算法、零泄漏打码与 HDR/SDR 渲染器。
- [Sources/VisionIntelKit](Sources/VisionIntelKit)：离线 OCR、文档 OOD 图标过滤、分栏排版分析与 Live Text 服务。
- [Sources/TranslationKit](Sources/TranslationKit)：系统离线翻译封装、术语占位符保护、语言方向判定与语言包下载协调。
- [Sources/IntelligenceOverlayKit](Sources/IntelligenceOverlayKit)：原图翻译擦除/排版/渲染引擎、翻译检查器面板、Live Text 覆盖控制器与共享浮条 UI。
- [Sources/OutputAndCloudKit](Sources/OutputAndCloudKit)：ISO Gain Map HEIC/JPEG 与 PQ16 PNG 导出、剪贴板载荷与置顶贴图窗。
- [Sources/AirCapCore](Sources/AirCapCore)：主状态机、双层画布编辑器、菜单栏/设置界面、快捷键管理、滚动 HUD 与启动引导。
- [Sources/AirCap](Sources/AirCap)：应用入口。

## 实测性能（Apple M5 / macOS 27.3，3024×1964）

以下数据来自本机 `AirCapVerify --perf-benchmark --suite hdr` 与滚动离线压测及不透明 HEIC `.RGBX8` 实测：

| 指标 | 中位耗时 | 备注 |
| --- | ---: | --- |
| `HDRInspector` SDR 快路径 | `0.0004 ms` | 零像素扫描 |
| `HDRInspector` Float16 / PQ16 | `1.15 ms` / `0.51 ms` | 8 核 SIMD / 查表 |
| `HDRToneMapper`（HDR → SDR P3） | `1.32 ms` | L1 Cache LUT |
| Metal Float16 passthrough | `2.60 ms` | 零拷贝共享纹理 |
| Backdrop Metal（SDR / HDR 冷渲染） | `3.78 ms` / `7.01 ms` | 内部不透明像素早退 |
| PNG-PQ16 无损导出 | `23.60 ms` | 8 核并行分带 Deflate |
| JPEG ISO Gain Map 导出 | `27.30 ms` | CoreImage + `.hdrImage` |
| HEIC ISO Gain Map 导出（不透明 / 含透明通道） | `87.87 ms` / `120.58 ms` | 不透明自动走 `.RGBX8`（体积 `-29.5%`，峰值 `4.00`） |
| SDR 剪贴板载荷（HDR → 8-bit P3） | `12.31 ms` | 兼容非 HDR 接收方 |
| 滚动长截图配准拼接（1600×1400 2×） | `P50 2.75 ms` / `P95 3.22 ms` | 静止帧 `P95 0.04 ms` |

## 构建、测试、验收与打包

```bash
# 运行全部单元测试（70 文件 / 547 用例 / 53 suites）
Scripts/test.sh

# 检查 UI 与架构不变量（含 README 相对链接校验）
Scripts/lint-ui-invariants.sh

# 编译正式版 Build/AirCap.app（验证版使用 --verify 输出到 Build/AirCapVerify.app）
Scripts/build-app.sh

# 全量门禁：lint + 547 单测 + 7 项端到端集成脚本 + 严格 codesign 校验
Scripts/verify-all.sh

# 性能基准测试
Scripts/bench.sh

# 正式打包 DMG（可选公证）
Scripts/package-release.sh
NOTARY_PROFILE=<keychain-profile> Scripts/package-release.sh
```
