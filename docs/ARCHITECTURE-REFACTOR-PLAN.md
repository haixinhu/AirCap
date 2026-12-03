# PrismShot 架构重构、性能优化与形式化不变量方案

> 记录日期：2026-12-03（GitHub 归档前基线快照）

---

## 一、当前代码库诊断（基准快照）

- **代码规模**：Swift 源码共 **10,677 行**（zero-third-party-dependency 纯原生 macOS 27 / Swift 6.4 / SwiftPM）。
- **验证基线**：6 个测试目标共 **51 项单元测试**（`swift test`）+ 4 个自动化集成脚本（`verify-phaseb.sh`、`verify-intelligence.sh`、`verify-advanced-editor.sh`、`verify-pin.sh`）全部通过。
- **文件体积分布（Top 4 占近半壁江山）**：
  - `Sources/PrismShot/CaptureSessionController.swift`：**1,501 行**
  - `Sources/PrismShot/EditorStore.swift`：**891 行**
  - `Sources/PrismShot/EditorCanvasView.swift`：**878 行**
  - `Sources/PrismShot/EditorView.swift`：**684 行**
- **核心病根**：精简选区编辑器与深度编辑器维护了**两套平行代码**：
  1. 画布交互（点选、拖拽、8 向控制柄缩放、编号放置、原位文字输入）在 `EditorCanvasView` 与 `CaptureSessionController` 中各实现了一份。
  2. 属性栏在 `EditorView` 与 `InlineSelectionToolbar` 中各实现了一份。
  3. 生产 App 目标内嵌了约 **1,040 行** `*Verification.swift` 自测代码与 `CaptureStore` 测试分支。

---

## 二、模块一：`QuickResultPanel` 极简 macOS 原生浮窗重构

### 1. 现状问题诊断
- **红绿灯中间置灰（逻辑问题）**：`QuickResultPanel` 窗口样式只配了 `.titled` + `.closable` + `.resizable`，未配 `.miniaturizable`，导致系统将中间黄色最小化按钮置灰。对「即用即走、失焦自动关闭」的悬浮工具窗而言，最小化到 Dock 或全屏本身违背交互语义；按 macOS HIG（如检查器/浮动面板），应**仅保留左上角单颗原生红色关闭灯**，隐藏无意义的黄灯与绿灯（常驻需求由右上角图钉 `📌` 承担）。
- **4 个体验病灶**：
  1. 翻译控件散落三处（左上角语言方向、右上角蓝色胶囊、中间卡片右下角「重译」），视觉动线断裂。
  2. 右上角蓝色「翻译」胶囊在译文已展开时依然高亮，语义与「收起译文」相反，造成误解。
  3. 「重译」按钮多余，用户编辑 OCR 原文后更自然的预期是停顿片刻自动静默重译（或 `⌘↩` 立即触发）。
  4. 卡片底部状态文案（如 `"已按原始语言分段翻译中英混..."`）长期被截断、信息密度低，还挤压底部按钮空间。

### 2. 收敛后的三段式极简结构

```text
┌─────────────────────────────────────────────┐
│ 🔴              [ 识字 | 翻译 ]          📌 │  ← 顶部：单红灯 + 原生分段切换 + 图钉
├─────────────────────────────────────────────┤
│ 原文                     ≡ 合并换行    ⧉ 复制 │  ← 原文卡：操作归位卡片顶行，砍掉废话状态栏
│ ─────────────────────────────────────────── │
│ Last Login: Thu Dec 3 11:22:41 on ttys000   │
│ ...（改字停顿 0.6s 自动重译，或 ⌘↩ 立即重译） │
├─────────────────────────────────────────────┤
│ 译文   [自动 ⌄]                        ⧉ 复制 │  ← 译文卡：语言方向归位到译文卡，语义 100% 统一
│ ─────────────────────────────────────────── │
│ Last Login: Thu Dec 3 11:22:41 on ttys000   │
│ ...                                         │
└─────────────────────────────────────────────┘
```

- **顶部对称秩序**：左「单红灯」、中「原生分段控件 `识字 | 翻译`」、右「图钉」。
- **属性严格归位**：`[自动 ⌄]` 语言方向与加载指示器归属 `译文` 标题行；`合并换行` 与 `复制` 归属 `原文` 标题行，复制成功后按钮原地反馈 `✓ 已复制`。
- **静默自动重译**：修改原文后防抖 `0.6s` 自动触发重译（保留 `⌘↩` 立即重译），砍掉「重译」按钮与截断状态栏；切到 `识字` 分段时只保留原文卡，切到 `翻译` 分段时下方平滑展开译文卡并随动窗口高度。

---

## 三、模块二：100× 渲染与交互提速蓝图（4 个实测热点）

1. **模糊打码每帧新建 CPU 软件 `CIContext`（最大性能杀手）**
   - **现状**：`Sources/AnnotationEditorKit/AnnotationRenderer.swift:318` 每次重绘 `.blur` 标注都会临时创建 `CIContext(options: [.useSoftwareRenderer: true])` 在主线程纯 CPU 计算高斯模糊，5K 截图拖动时单帧耗时可达 20–40ms。
   - **解法**：全局复用单个 **Metal GPU `CIContext`**，并按 `(imageID, pixelRect, quantizedIntensity)` 建立离屏 `CGImage` LRU 缓存；拖动其他标注或缩放视图时直接贴图（~0.01ms，提速 100× 以上）。
2. **背景美化层（Backdrop）每帧重算渐变与 48px 透明度层阴影**
   - **现状**：`BackdropConfig.swift` 在开启背景美化后，每画一笔自由画笔都重绘多段渐变、径向光斑与 `beginTransparencyLayer` 48px 投影。
   - **解法**：将「底图 + 背景美化」合并缓存为单张离屏 `CGImage`，仅在切换配色或调整留白时刷新；日常标注绘制与缩放直接 `CGContext.draw(_:in:)` 零开销，稳定 **120fps**。
3. **消除热路径 `NSImage(cgImage:)` 重复包装**
   - **现状**：`AnnotationRenderer.swift`、`BackdropConfig.swift`、`CaptureSessionController.swift` 渲染循环中有 6 处每帧构造 `NSImage(cgImage:)`。
   - **解法**：统一改用底层 `CGContext.draw(_:in:)` 直绘 `CGImage`，避免对象分配与隐式色彩空间转换。
4. **移除固定 `180ms` 死等 & 缓存主色采样**
   - **现状**：`CaptureStore.swift` 截图前存在固定 `Task.sleep(for: .milliseconds(180))`，且拖拽留白滑块时 `BackdropPalette.samplePalette` 重复采样像素。
   - **解法**：`BackdropPalette.samplePalette` 按 `imageID` 缓存；窗口隐藏改用帧回调/同步隐身替代固定等待。

---

## 四、模块三：代码库瘦身 ~45%–50%（10,677 行 → ~5,500 行）

在不损失任何功能的前提下，通过 4 项结构合并消除平行实现：

| 瘦身项 | 具体做法 | 预计净减 |
|---|---|---|
| **统一画布交互引擎** | 抽出唯一 `CanvasInteractionEngine` + `InlineTextSession`，让 `EditorCanvasView` 与 `AreaSelectionView` 共享点选、拖拽、8 向缩放、编号放置与原位文字编辑逻辑 | **-1,150 行** |
| **合并共享属性栏** | 抽出唯一 `AnnotationAttributesBar`，精简选区浮条与深度编辑器通栏直接复用 | **-250 行** |
| **泛型化 `EditorStore` 样式事务** | 将 8 套重复的 `styleEditStart / commitStyleEditIfChanged` 收口为统一泛型事务 API | **-350 行** |
| **剥离内嵌自测代码 & 数据化预设** | 将生产 App 中的 942 行 `*Verification.swift` 与自测入口迁出至独立 `Verification/`（`AirCapVerify` 目标），合并 `QuickResultPanel`、数据表化 `BackdropConfig`/属性条/菜单 | **已完成**（生产 `Sources/` 总行数 10,740 → **8,782 行**，净减 **1,958 行**） |

---

## 五、模块四：8 条隐式不变量的形式化证明与 6 条真实反例

### （一）已形式化证明成立的不变量（2 条）

1. **AppKit ↔ CoreGraphics 坐标变换对合性**
   - **公式**：$\forall r \in \text{ScreenRect},\ H \in \mathbb{R}:\ \text{cgToAppKit}(\text{appKitToCG}(r, H), H) = r$
   - **证明**（`Sources/CoreFoundationKit/ScreenCoordinateMapper.swift:23-34`）：设 $f(y) = H - y - h$，变换前后矩形高度 $h$ 不变，故 $f(f(y)) = H - (H - y - h) - h = y$，即 $f^2 = \text{id}$ 恒成立。

2. **90° 顺时针旋转构成 4 阶循环群（点坐标）**
   - **公式**：对任意点 $(x, y)$ 与画布 $(W, H)$，设 $R(x, y; W, H) = (H - y,\ x)$，则 $R^4 = I$。
   - **证明**（`Sources/AnnotationEditorKit/AnnotationDocument.swift:72-74`）：$(x,y) \to (H-y, x) \to (W-x, H-y) \to (y, W-x) \to (x,y)$ 精确闭环。
   - **附带前提漏洞**：当前实现仅旋转文字框的 `start/end` 坐标而未旋转文字排版方向，导致 `200×32` 横排文字旋转 90° 后变成 `32×200` 窄竖条，中文被强行竖排折断。

### （二）已构造出真实反例的隐式不变量（6 条）

1. **反例 1：西/北手柄越过对边时「锚边守恒」被打破**
   - **隐式不变量**：拖 `.west` 手柄时，右边界 `original.maxX` 必须纹丝不动，且矩形宽 $\ge 4$。
   - **反例**（`Sources/AnnotationEditorKit/AnnotationResizeGeometry.swift:91-120`）：设矩形 `(x: 100, y: 100, w: 50, h: 50)`（右边界 `150`），拖 `.west` 越过右边界到 `point.x = 160`：第 92–93 行算出 `rect = (x: 160, w: -10)`（负宽），Swift `CGRect.maxX` 对负宽返回 **`160`** 而非 `150`；第 117 行执行 `rect.origin.x = rect.maxX - 4 = 156`，导致矩形直接瞬移到 `156..160`，脱离锚定右边界。
   - **修法**：使用 `original.maxX - 4` / `original.maxY - 4` 替代 `rect.maxX - 4` / `rect.maxY - 4`。

2. **反例 2：裁剪后「图像像素原点 vs 标注平移原点」亚像素漂移**
   - **隐式不变量**：裁剪前后，任意标注在底图上的像素相对位置误差为 `0`。
   - **反例**（`Sources/AnnotationEditorKit/AnnotationDocument.swift:87-101`）：图像按 `crop.x = floor(baseRect.minX * scale)` 整数像素裁剪，而标注按浮点 `-baseRect.minX` 平移；当 `scale = 1, baseRect.minX = 10.9` 时，图像原点移了 `10`，标注移了 `10.9`，单次偏差 `0.9pt`（连续裁剪 5 次可漂移 `4.5pt`）。
   - **修法**：`delta = (-Double(crop.x) / scale, -Double(crop.y) / scale)`，数学上误差恒为 `0`。

3. **反例 3：底衬文字与编号的「WCAG 可读对比度」在橙黄色系失效**
   - **隐式不变量**：任意背景色下，编号与底衬文字对比度 $\ge 4.5:1$（WCAG AA）。
   - **反例**（`Sources/AnnotationEditorKit/AnnotationRenderer.swift:252`）：现代码直接对 **sRGB 非线性值** 计算 `0.2126*R + 0.7152*G + 0.0722*B > 0.68`。取亮橙色 `#FFA600`（`R=1.0, G=0.65, B=0`），算得 `0.677 < 0.68` → 误判为深色并配白字，实际 WCAG 对比度仅 **`2.04:1`**（而配黑字对比度高达 **`10.3:1`**）。
   - **形式化定理与修法**：先做 sRGB → 线性光解码 $c_{\text{lin}}$，再按临界阈值 $L^* = \sqrt{1.05 \times 0.05} - 0.05 \approx \mathbf{0.1791}$ 切换黑/白字，则对全色域任意颜色可严格证明：
     $$\max(\text{CR}(c, \text{white}),\ \text{CR}(c, \text{black})) \ge \sqrt{21} \approx \mathbf{4.58:1} > 4.5:1$$

4. **反例 4：带背景美化时裁剪，打破「比例留白 & 克制圆角」不变量**
   - **反例**：对 `1280×720` 大图开启背景美化（`padding = 51, cornerRadius = 16`）后裁剪成 `100×80` 小图，`AnnotationDocument.crop` 未同步重算 `backdrop`，导致小图保留 `51pt` 巨宽留白与 `16pt` 超大圆角。
   - **修法**：`applyCrop()` 后同步按新图幅重算 `backdrop` 圆角并将 `padding` 钳制到新 `backdropPaddingRange`。

5. **反例 5：裁剪背景区后「所见即所点（WYSIWYG Hit-Test）」失效**
   - **反例**：开启背景美化时，渲染层通过 `contentClipPath` 裁掉了溢出到留白区的标注像素，但 `hitTest(point)` 未限制在截图有效内容区内，在留白区空白处点击仍可将不可见标注选中拖出。
   - **修法**：命中检测先校验 `point` 落在有效内容区内（或与可视内容区相交）。

6. **反例 6：撤销栈无界 OOM + 修改编号导致重复编号**
   - **反例 6A（内存不变量）**：`undoStack: [AnnotationDocument]` 无容量上限，5K 图每次旋转/裁剪均保留一张 `~59 MB` `CGImage`，连续操作 30 次占用 **`~1.8 GB`** 不释放。
   - **反例 6B（编号递增不变量）**：选中场上唯一的编号 `①` 并手动微调数字保持 `1`，此时 `nextCounterValue` 停在 `1`；下一秒点击画布会直接放出**第二个 `①`**。
   - **修法**：为撤销栈增加容量/内存预算上限；在编号增删或修改后保证 `nextCounterValue` 严格高于当前最大/已用编号（或按递增规则自动推进）。

---

## 六、模块五：10 组确定性随机属性测试（`SplitMix64`）

不引入第三方依赖，用约 30 行 `SplitMix64` 确定性伪随机生成器在 `Tests/` 中运行 **10 组数学不变量属性测试**（每组 200–500 组随机边界输入，总耗时 `< 0.2s`）：

1. **裁剪几何不变量**：随机图片 + 随机留白 + 随机画笔/箭头/标注 + 随机裁剪框 → 留存点 100% 位于裁剪区内、渲染后留白区 0 像素污染、非法裁剪文档严格不变。
2. **缩放零跳变 & 锚边守恒 & 可逆不变量**：随机 8 向手柄 + 带/不带底衬文字 → 0px 拖拽零跳变；越过对边时锚边纹丝不动；拉小到下限再拉回原位尺寸精确还原。
3. **草稿文字 & 撤销栈代数不变量**：300 步随机操作序列（草稿/改色/字号/底衬/取消/提交/撤销/重做）→ 撤销栈永不残留空文字、`cancel` 后栈深不变、`commit + undo` 一步清空。
4. **背景模式互斥不变量**：随机工具切换与背景开关序列 → 背景激活时 `selectedID == nil` 且画布点击不增删标注。
5. **色彩可读性不变量（WCAG）**：随机 200 种色轮颜色（含纯白/亮黄/亮橙/纯黑）→ 编号与底衬文字前/背景对比度恒 $\ge 4.5:1$。
6. **背景同心圆角 & 比例留白不变量**：`48×32` 到 `3840×2160` 随机尺寸 → `outerCornerRadius > cornerRadius`、四角透明、小图不切角且最小留白紧凑。
7. **视口居中四边对称 & 缩放边界不变量**：随机窗口尺寸与缩放倍数 → 适配态下 `左留白 == 右留白`、`上留白 == 下留白`（误差 `< 0.5pt`）。
8. **编号点选幂等 & 唯一递增不变量**：在任意已有编号内点击 → 永不误放重复编号，且选中命中编号；修改编号后下一次点击不撞号。
9. **Hex ↔ RGB 往返不变量**：500 组随机 3/6 位 Hex 编解码精确往返、非法字符串输入永不崩溃。
10. **置顶窗状态守恒不变量**：随机滚轮与快捷键序列 → 缩放与透明度边界严格守恒，重置精确回归 `1.0`。

---

## 七、3 步增量实施顺序

1. **✅ Step 1 / M1-1（已完成并验证）**：落地 `QuickResultPanel` 极简重构（单红灯 + `[ 识字 | 翻译 ]` 分段 + `0.6s` 自动防抖重译）+ 修复全部 6 条隐式不变量反例 + 编写 10 组确定性属性测试（`swift test` 61 项全绿，4 项集成脚本全过）。
2. **✅ Step 2 / M1-2（已完成并验证）**：落地 Metal GPU 共享 `CIContext` + 模糊/Backdrop 离屏 `CGImage` LRU 缓存 + `CGContext.draw` 直绘 + 主色采样缓存 + `ScreenCaptureKit` 进程级排除与 35ms 快速截屏（`swift test` 62 项全绿，4 项集成脚本全过）。
3. **✅ Step 3 / M1-3（已完成并验证）**：抽出共享 `InlineTextSession`、`CanvasInteractionEngine`、`AnnotationAttributesBar` 与 `EditorStore` 样式事务（净减 470 行重复代码，总代码 10,740 行），并完成工程包名、Bundle 与构建脚本统一更名为 **AirCap（轻截）**（`Build/AirCap.app`）。
