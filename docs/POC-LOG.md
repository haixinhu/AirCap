# Gate 0 验证记录

## 环境

- macOS 27.2.1 (26B131)，arm64。
- Xcode 27.2 (27B52)。
- Swift 6.4.2。
- macOS SDK 27.2 (26B118)。
- 本机使用有效 Apple Development 身份完成开发签名。

## 构建与测试

- `swift test`：通过。
- Swift Testing：2 个算法测试通过，覆盖混合显示器坐标往返转换、显示器本地裁剪坐标、801×601 @2x 奇数像素逻辑尺寸。
- Release 构建：通过。
- `codesign --verify`：通过。
- App 体积约 440 KB；这只是 Gate 0 诊断包，不是最终产品体积。
- `spctl --assess`：拒绝，原因是当前仅开发签名、未公证；不视为正式发布验收通过。

## POC-1：真实抓屏

- 直接运行已签名 App 可执行文件时，真实 ScreenCaptureKit 抓屏成功。
- 多次结果：2940×1912 px，scale 2.0，单次调用约 41.6–52.1 ms。
- 已读取 `/tmp/prismshot-gate0-capture.png` 确认内容为当时真实桌面，不是静态示例图。
- 这些次数只是功能验证，不构成 P95 或性能达标结论。
- 正常通过 LaunchServices `open` 启动时，新 Bundle 的屏幕录制授权尚未生效，日志明确显示需要授权并重启。
- 待办：用户在系统设置中为 PrismShot Gate 0 开启屏幕录制后，重新运行正常 App 抓屏。

## POC-2：菜单栏与全局热键

- Carbon `RegisterEventHotKey` 注册成功。
- 使用 macOS System Events 真实发送 Control+Option+Command+P。
- App 实际收到并记录：“全局热键已真实触发 1 次”。
- 结果文件：`/tmp/prismshot-hotkey-result.txt`。
- 菜单栏项目使用 NSStatusItem，菜单项真实提供打开诊断窗口和退出功能。

## POC-3：Vision OCR

### 发现的问题

- 默认 accurate 路径在自检中多次触发 8 秒超时。
- fast 路径把中英混排测试图识别成乱码。
- 本机 SDK 实测 fast 支持语言为 en-US、fr-FR、it-IT、de-DE、es-ES、pt-BR，不支持中文；因此不能把 fast 当作中英混排通用兜底。

### 定位过程

- 独立请求强制 GPU accurate：同一测试图约 0.34 秒正确识别。
- CPU accurate：约 13 秒正确识别。
- 直接执行二进制与正常前台 App 的耗时存在明显差异。
- 将 `@concurrent` 机械地加到 Vision 调用上反而出现约 12 秒路径。
- MainActor 原生异步调用配合 GPU 和超时竞速，在正常前台 App 中获得正确快速结果。

### 最终实现与结果

- 中文 OCR 使用 accurate，并为 Vision 主计算阶段选择已支持的 GPU。
- fast 降级前检查实际支持语言，中文不再进入 fast 路径。
- 保留 8 秒超时保护。
- 正常 `open` 启动后最终两次结果均正确：`PrismShot OCR 真实识别测试 12345`。
- 最终耗时约 211.5 ms；另一次约 213.3 ms。
- 这两个样本只证明本机前台场景可用，不推广为所有设备性能。
- 待办：以人为阻塞方式专项验证 8 秒超时后原生 Vision 工作是否继续占用资源；本次成功路径没有触发超时，不能宣称取消问题已解决。

## POC-4：Translation、浮层与界面

- 首次 Translation 返回语言包未安装；后续真实翻译成功。
- 最终翻译结果：`截图已经准备好了。`，约 85.7–101.8 ms。
- NSPanel 实际执行显示、2 秒后关闭，并恢复触发角设置。
- 全局热键自检、OCR、Translation 和浮层均来自真实 API 日志。
- 诊断窗口曾出现在左侧副屏，主屏截图未显示；通过 CGWindow 窗口 ID 直接截图已确认真实 SwiftUI 界面正常渲染。
- 窗口截图：`/tmp/prismshot-gate0-window.png`。

## 本阶段结论

模块化工程、构建、单测、真实抓屏 API、前台 OCR、Translation、全局热键和诊断界面均已验证。正常 Bundle 的屏幕录制授权和 OCR 强制超时取消仍是明确的待验项，不进入下一阶段功能宣传。
