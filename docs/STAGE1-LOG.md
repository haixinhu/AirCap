# 第 1 阶段自动验证记录

## 构建与单测

- `swift test`：4 个测试通过。
  - 混合显示器坐标往返转换。
  - 801×601 @2x 奇数像素逻辑尺寸。
  - 物理像素裁剪与图像边界收敛。
  - Retina PNG 144 DPI 元数据。
- Release 构建与 `codesign --verify` 通过。
- 当前仅 Apple Development 开发签名，未公证，不是正式发布包。

## 可重复自动回归

运行：

```bash
Scripts/verify-stage1.sh
```

脚本会构建 App、编译真实鼠标事件驱动器，并自动执行：

1. 全屏截图。
2. 冻结画面区域拖拽。
3. 窗口悬停选择与抓取。
4. 重复上次区域。
5. PNG/TIFF 剪贴板检查。
6. 全部单元测试。

最后一次结果：`Stage 1 automated verification passed.`

## 实际输出检查

| 模式 | 实际结果 | 输出文件 |
| --- | --- | --- |
| 全屏 | 2940×1912 px | `/tmp/prismshot-stage1-fullscreen.png` |
| 区域 | 800×600 px，对应 400×300 pt @2x | `/tmp/prismshot-stage1-area.png` |
| 窗口 | 2940×1676 px，真实窗口与阴影 | `/tmp/prismshot-stage1-window.png` |
| 重复区域 | 800×600 px，与区域结果一致 | `/tmp/prismshot-stage1-repeat.png` |

四张图片均已通过读取媒体内容确认，不是仅凭日志判断成功。

剪贴板实际包含 PNGf 与 TIFF picture；PNG 数据长度与验证输出文件一致。JP2 color space fallback 是系统生成额外剪贴板表示时的提示，PNG/TIFF 主路径已验证。

## 主窗口

正常通过 `open` 启动后，主窗口已用 CGWindow ID 截图确认，位置为主屏可见区域。

最终界面截图：`/tmp/prismshot-stage1-ui-final.png`。无截图时复制与保存按钮已禁用，内容按顶部对齐。

## 权限边界

直接运行已签名可执行文件的验证路径可继承已有抓屏授权，真实截图成功。正常新 Bundle 仍需用户在系统设置中允许 PrismShot 屏幕录制；没有修改 TCC 数据库或绕过系统授权。
