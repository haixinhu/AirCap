# PrismShot 项目交接文档

> 文档日期：2026-12-02  
> 当前版本：0.9.1（CFBundleVersion 10）  
> 项目代号：PrismShot（正式名称未定）  
> 交接性质：可运行的原生 macOS 开发版，不是报告中的完整正式版

## 1. 项目位置与快速开始

### 1.1 路径

项目根目录：

```text
/Users/huhaixin/Downloads/macOS 27 原生截图应用调研/PrismShot
```

当前可运行 App：

```text
/Users/huhaixin/Downloads/macOS 27 原生截图应用调研/PrismShot/Build/PrismShot.app
```

功能账本：

```text
docs/STATUS.md
```

### 1.2 接手后先执行

```bash
cd '/Users/huhaixin/Downloads/macOS 27 原生截图应用调研/PrismShot'
swift test
Scripts/verify-all.sh
open Build/PrismShot.app
```

正常启动后，首次使用真实截图时，需要在 macOS“屏幕与系统音频录制”设置中允许 PrismShot。若系统要求重启，请退出并重新打开 App。开发验证过程没有修改 TCC 数据库，也没有绕过系统授权。

### 1.3 当前交付状态

- 原生 Swift Package Manager 工程，无 `.xcodeproj` 必需项。
- `swift build` 和 Release 构建通过。
- `codesign --verify` 通过，使用本机 Apple Development 身份。
- 当前 `.app` 约 1.8 MB，包含 arm64 单架构可执行文件。
- 未做 Apple 公证，不属于正式对外分发包。
- 已实现功能均有真实 macOS API 路径，没有静态假截图、假 OCR、假翻译或假按钮。

## 2. 当前验证环境

| 项目 | 当前值 |
| --- | --- |
| macOS | 27.2.1（26B131） |
| 硬件架构 | arm64 |
| Xcode | 27.2（27B52） |
| Swift | Apple Swift 6.4.2 |
| SDK | macOS 27.2 |
| Swift tools | 6.4 |
| 最低系统 | macOS 27.0 |
| Bundle ID | com.prismshot.app.dev |
| 构建版本 | 0.9.1（10） |

本机存在有效 Apple Development 签名身份。证书账号、团队信息等敏感细节不记录在交接文档中。

## 3. 架构与模块职责

项目采用“宿主 App + 7 个本地 Swift Package 模块”。

| 模块 | 主要职责 | 依赖 |
| --- | --- | --- |
| CoreFoundationKit | 多屏坐标转换、物理像素裁剪、逻辑尺寸和通用值类型 | 无业务模块 |
| CaptureKitEngine | ScreenCaptureKit 抓屏、窗口枚举、区域裁剪、重复区域、延时倒计时 | CoreFoundationKit |
| VisionIntelKit | Vision OCR、二维码/条码识别 | CoreFoundationKit |
| TranslationKit | Apple Translation、语言方向、混排分段、语言包准备 | CoreFoundationKit |
| ImageProcessingKit | 叠加图模型与渲染、Backdrop 配置和渲染 | CoreFoundationKit |
| AnnotationEditorKit | 标注文档、几何、渲染、旋转/裁剪、8 向缩放、Backdrop 合成 | CoreFoundationKit、ImageProcessingKit |
| OutputAndCloudKit | PNG/TIFF、剪贴板、保存、置顶窗口、GIF 导出 | CoreFoundationKit |
| PrismShot（App） | 菜单栏、热键、主窗口、编辑器、业务状态协调和自动验收入口 | 以上全部模块 |

补充说明：

- `VisionIntelKit` 与 `TranslationKit` 相互独立，不把 Translation 当成 Vision 的子功能。
- 没有引入 OpenCV、第三方 OCR、云翻译、外部模型或外部运行时。
- 没有默认引入 Metal；马赛克当前使用 Core Image 软件渲染路径。
- `ImageProcessingKit` 已建立，但滚动长截图的拼接引擎尚不存在。

## 4. 已实现功能与边界

### 4.1 截图与输出

| 功能 | 已实现内容 | 当前边界 |
| --- | --- | --- |
| 区域截图 | ScreenCaptureKit 冻结帧、拖拽选区、Shift 正方形、Esc 取消、多屏面板、物理像素裁剪 | 没有高级放大镜、WASD 微调、边缘吸附 |
| 全屏截图 | 截取光标所在显示器 | 没有额外的指定屏选择界面 |
| 窗口截图 | 真实窗口枚举、悬停高亮、点击抓取、Z-Order、排除自身进程、保留阴影 | 保留/去除阴影切换未提供 |
| 重复上次区域 | 持久化显示器 ID 和本地选区，重新抓屏 | 显示器热插拔的完整恢复压力测试未完成 |
| 延时截图 | 3/5/10 秒、真实倒计时 NSPanel、取消、隐藏 HUD 后抓屏 | 取消属于当前倒计时任务的协作式中止 |
| 剪贴板 | 真实 PNG 与 TIFF 写入、DPI 设置、写入结果检查 | Slack/Figma 等目标 App 的兼容矩阵未完成 |
| PNG 保存 | NSSavePanel、原子写入、异步编码 | 保存面板实际 UI 自动化未覆盖 |
| 截图置顶 | NSPanel 跨桌面、拖拽、20%–400% 缩放、1–9 透明度、Esc 关闭、半透明去阴影 | 当前为实用置顶窗口，不包含历史管理 |

### 4.2 基础与高级编辑器

| 功能 | 已实现内容 | 当前边界 |
| --- | --- | --- |
| 标注选择 | 选中、移动、删除、颜色和线宽修改 | 无对象复制/粘贴和图层重排 |
| 箭头 | 直线箭头、头部几何计算 | 曲线箭头、双箭头未实现 |
| 矩形与椭圆 | 描边、拖拽创建、8 向缩放 | 填充、手绘风格未实现 |
| 文字 | 创建文本、双击原生 NSTextField 原位编辑、缩放时调整字号 | 气泡底框、指引尖角未实现 |
| 自由画笔 | 逐点轨迹、移动、旋转、缩放、导出 | 速度变宽未实现 |
| 高亮 | 乘法混合，保持黑色内容可见 | 无更多笔帽/形状选项 |
| 聚光灯 | 镂空遮罩、1–9 暗度调整 | 无多区域联合编辑的高级策略 |
| 马赛克 | Core Image 真实像素化，边缘 Alpha 测试通过 | 高斯模糊、小区域置乱、仅文字打码未实现 |
| 裁剪与旋转 | 裁剪、90° 旋转、标注与叠加图同步变换、Undo/Redo | 仍主要依赖文档快照，不是完整参数化非破坏性模型 |
| 8 向缩放 | 选中对象控制柄、最小尺寸、文字字号和画笔轨迹缩放 | 控制柄样式与交互仍可继续细化 |
| 图片叠加 | 真实 PNG/JPEG 读取、透明度、拖拽/方向键 1px 对齐、旋转/裁剪同步 | 拉帘扫描、差值热图未实现 |
| 双帧 GIF | 两帧真实渲染、循环播放、保存及重新解码验证 | 无多帧时间轴编辑器 |
| Backdrop | 渐变、内边距、圆角、阴影、样式调整、实际扩展导出尺寸 | 当前为预设渐变和参数调整，非完整模板库 |

渲染顺序为：Backdrop/底图 → 叠加图 → 聚光灯遮罩 → 矢量标注和文字。Backdrop 内边距会同步影响画布、标注、叠加图及最终导出像素尺寸。

### 4.3 本地 OCR、Translation 与二维码

| 功能 | 已实现内容 | 当前边界 |
| --- | --- | --- |
| Vision OCR | 真实本地识别、GPU accurate、8 秒等待超时、按 fast 支持语言限制降级 | 强制超时后的底层资源回收仍需专项验证 |
| OCR 原文 | 查看、编辑后翻译、复制 | 无文档结构化导出 |
| Apple Translation | 自动/手动中英方向、混排分段、保留标识符和数字、译文复制 | 其他语言对和断网场景未覆盖 |
| 缺语言包 | 通过 Apple 系统准备界面下载/准备并重试 | 下载取消、断网、更多语言对仍需测试 |
| 二维码/条码 | QR、Micro QR、EAN-13、Code 128、Data Matrix，按系统支持过滤 | 实际生产图片类型还需持续扩充 |
| 链接操作 | 结果复制；仅 HTTP/HTTPS 可主动打开，其他协议拦截 | 自动测试不会启动外部浏览器 |

特别说明：中英混排曾触发 `unableToIdentifyLanguage`，当前采用按原始语言分段的 Apple Translation 处理，已通过自动验收，并保留英文标识符和数字。

## 5. 尚未开发的功能

### 编辑器与效率工具

- 曲线箭头、双箭头。
- 文字气泡和指引尖角。
- 画笔速度变宽、手绘风格。
- 高斯模糊、小区域像素置乱、仅文字打码。
- 高级选区放大镜、WASD 微调、边缘吸附。
- 距离和尺寸测量标尺。
- 叠加图拉帘扫描、差值热图。
- 滚动长截图及其生产级拼接引擎。

### 输出、系统与发布

- S3 兼容对象存储上传。
- 自动保存目录与文件名模板。
- 正式公证、自动更新和正式发布体系。
- 完整的参数化非破坏性文档模型。

## 6. 仍需补实验证或增强的项目

1. 正常 `.app` 获屏幕录制授权后的完整主窗口流程。
2. 保存面板的实际 UI 自动化。
3. 人为阻塞 Vision 后的取消、底层资源回收及后续任务恢复。
4. Translation 下载取消、断网和更多语言对。
5. 多显示器热插拔和捕获中重建压力测试。
6. 系统级 XCUIApplication 自动化；当前编辑器主要通过应用内手势驱动和真实导出验证。
7. XCTMetric 性能、内存和长期稳定性验收。

## 7. 自动化测试体系

### 7.1 单元测试

当前共 **34 项 Swift Testing 测试全部通过**，按目标拆分如下：

| 测试目标 | 数量 | 主要覆盖 |
| --- | --- | --- |
| CoreFoundationKitTests | 5 | 多屏坐标、奇数像素、无效/越界裁剪、向外取整 |
| OutputAndCloudKitTests | 7 | DPI、异步剪贴板/落盘、置顶缩放与透明度、GIF 帧数与循环 |
| ImageProcessingKitTests | 2 | 叠加图逻辑尺寸、透明度、缩放坐标 |
| TranslationKitTests | 2 | 自动语言方向、空文本拒绝 |
| VisionIntelKitTests | 2 | 真实二维码解码、空白图无结果 |
| AnnotationEditorKitTests | 16 | 箭头、旋转/裁剪、马赛克、叠加像素、8 向缩放、画笔、高亮、聚光灯、Backdrop |
| 合计 | 34 | 全部通过 |

### 7.2 一键全量回归

```bash
Scripts/verify-all.sh
```

该脚本会依次运行：

1. `verify-stage1.sh`：全屏、区域、窗口、重复区域、剪贴板。
2. `verify-stage2.sh`：真实编辑、旋转、撤销/重做、裁剪、画布手势。
3. `verify-intelligence.sh`：OCR、双向翻译、混排、二维码、安全协议、缺包准备与重试。
4. `verify-delay.sh`：到时抓屏、取消倒计时、非法延时。
5. `verify-pin.sh`：置顶窗口真实可见性、跨桌面、缩放、透明度、关闭。
6. `verify-overlay.sh`：真实叠加图读取、透明度、1px 对齐、双帧 GIF。
7. `verify-advanced-editor.sh`：原位文本、8 向缩放、画笔、高亮、聚光灯、Backdrop 开关和导出。

最近结果：

```text
Stage 1 automated verification passed.
Stage 2 automated verification passed.
Intelligence automated verification passed.
Delay automated verification passed.
Pin automated verification passed.
Overlay automated verification passed.
Advanced editor automated verification passed.
All automated unit and integration checks passed.
```

补充说明：本轮回归曾出现一次 Translation 启动/状态时序相关的暂时失败，独立复跑与统一回归随后通过。该现象仍提示语言服务存在环境依赖，不能把最终通过理解为永久免除波动。

### 7.3 单独构建与签名

```bash
Scripts/build-app.sh
codesign --verify --verbose=2 Build/PrismShot.app
```

Apple 时间戳服务曾出现一次暂时不可用，按原签名流程重试后恢复。没有通过关闭时间戳或放宽断言绕过。

## 8. 源码索引

| 内容 | 路径 |
| --- | --- |
| 包与依赖声明 | `Package.swift` |
| App 入口、主窗口、菜单栏 | `Sources/PrismShot/PrismShotApp.swift` |
| 截图与输出状态协调 | `Sources/PrismShot/CaptureStore.swift` |
| 多屏选区与窗口选择 | `Sources/PrismShot/CaptureSessionController.swift` |
| 抓屏、窗口和区域算法 | `Sources/CaptureKitEngine/CaptureService.swift` |
| 延时截图 | `Sources/CaptureKitEngine/DelayedCaptureCoordinator.swift` |
| OCR | `Sources/VisionIntelKit/OCRService.swift` |
| 二维码/条码 | `Sources/VisionIntelKit/BarcodeService.swift` |
| 翻译与混排 | `Sources/TranslationKit/TranslationService.swift` |
| 语言包准备 | `Sources/TranslationKit/TranslationDownloadCoordinator.swift` |
| 编辑器状态与操作 | `Sources/PrismShot/EditorStore.swift` |
| 画布与原生手势 | `Sources/PrismShot/EditorCanvasView.swift` |
| 标注模型 | `Sources/AnnotationEditorKit/Annotation.swift` |
| 文档与变换 | `Sources/AnnotationEditorKit/AnnotationDocument.swift` |
| 8 向缩放 | `Sources/AnnotationEditorKit/AnnotationResizeGeometry.swift` |
| 图像合成 | `Sources/AnnotationEditorKit/AnnotationRenderer.swift` |
| Backdrop | `Sources/ImageProcessingKit/BackdropConfig.swift` |
| 叠加图 | `Sources/ImageProcessingKit/OverlayImage.swift` |
| PNG/TIFF 输出 | `Sources/OutputAndCloudKit/ImageOutputService.swift` |
| 置顶窗口 | `Sources/OutputAndCloudKit/PinnedWindowManager.swift` |
| GIF 导出 | `Sources/OutputAndCloudKit/GIFExporter.swift` |
| 功能状态 | `docs/STATUS.md` |
| 测试脚本 | `Scripts/verify-*.sh` |

## 9. 数据、隐私与安全边界

- OCR 使用 Apple Vision，Translation 使用 Apple Translation，二者独立。
- 正常产品路径不使用第三方 OCR 或云翻译。
- 原始截图和编辑结果只在用户明确执行复制、保存、置顶、上传等动作时输出。
- 剪贴板写入会检查结果，不会默认静默成功。
- 二维码链接只有 HTTP/HTTPS 才允许用户主动打开，其他协议拒绝。
- 验证模式会在 `/tmp` 写入真实截图、编辑结果、GIF 和日志；这些是测试产物，不是正常用户的默认落盘策略。
- 临时验证文件没有实现自动 TTL 清理。后续交接者应按需自行清理，不把当前状态描述为完整隐私生命周期。
- 当前没有 S3 上传实现，也没有云同步或自动上传行为。

## 10. 后续开发建议顺序

### P0：先把验收补齐

1. 完成正常 `.app` 授权后的主窗口全流程。
2. 将保存面板和更多原生 UI 操作纳入 XCUIApplication。
3. 专项验证 Vision 超时后的底层资源回收。
4. 增加多显示器热插拔压力测试和性能/内存基准。

### P1：补齐核心产品差距

1. 将文档模型升级为真正参数化非破坏性结构：原始底图、CropRect、旋转参数、标注、叠加层、Backdrop 配置。
2. 增加高级选区放大镜、WASD 微调、边缘吸附和窗口阴影选项。
3. 增加曲线/双箭头、文字气泡、速度变宽和手绘样式。
4. 完善像素标尺及拉帘/差值比较。

### P2：长截图

严格沿用既定算法方向：

```text
行指纹快速定位
→ 多分区 Vision 配准（快速匹配失败时启用）
→ 原始像素统一校验
→ 增量条带保存
→ 失败保留锚点
```

禁止仅凭 Vision 返回结果或多数投票直接确认拼接。失败时必须保留已确认内容与锚点，不能跳过无法匹配的区域生成看似完整的长图。

### P3：输出与正式发布

1. 自动保存目录和文件名模板。
2. S3 上传与 Keychain 凭据管理。
3. Developer ID、公证、自动更新、回滚和正式发布验收。

## 11. 交接结论

当前 PrismShot 已具备真实可用的截图、基础编辑、高级编辑、OCR、Translation、二维码、置顶和叠加比较能力，且已有 34 项单元测试和覆盖主要功能路径的自动回归。

但它仍然不是报告中的完整正式版本。最重要的后续工作是：授权与原生 UI 验收、严格非破坏性模型、长截图、S3、自动保存及正式发布体系。

接手后请不要把“当前能运行”直接写成“34 项报告功能全部完成”，也不要把自动脚本通过当成所有平台、所有显示器和所有语言环境下的统一保证。
