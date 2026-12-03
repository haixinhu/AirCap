# 第 2 阶段基础编辑器验证

## 构建与算法测试

- `swift test`：7 个测试全部通过。
- AnnotationEditorKit 单独编译通过。
- 新增测试：
  - 箭头头部对称与零长度处理。
  - 90° 旋转后的图像尺寸和标注坐标。
  - 裁剪后的标注平移与真实渲染像素尺寸。
- Release 构建及开发签名校验通过。

## 可重复自动回归

```bash
Scripts/verify-stage2.sh
```

脚本自动完成：

1. 真实全屏截图作为编辑器输入。
2. 添加箭头、矩形、椭圆、文字和马赛克。
3. 渲染并导出标注图。
4. 旋转并导出。
5. Undo 验证尺寸恢复，Redo 后裁剪并导出。
6. 复制最终编辑图片到剪贴板。
7. 正常启动原生编辑器窗口，直接调用与 NSView 鼠标回调相同的画布手势处理路径。
8. 自动断言：标注数 1、撤销后 0、重做后 1。

最后输出：

```text
Stage 2 automated verification passed.
画布手势驱动标注数：1，撤销后：0，重做后：1
```

## 输出图片

- `/tmp/prismshot-stage2-annotated.png`：多种真实标注。
- `/tmp/prismshot-stage2-rotated.png`：旋转后的底图和标注。
- `/tmp/prismshot-stage2-editor.png`：旋转、撤销/重做、裁剪后的最终结果。
- `/tmp/prismshot-stage2-ui-editor.png`：画布手势生成并重做后的箭头导出。

以上文件均已读取并检查实际图像内容。

## 验证边界

系统级 CGEvent 原生窗口点击在当前多屏环境中未可靠命中，因此不把它写成通过。自动验收已改为应用内画布手势驱动，直接执行 NSView mouseDown/mouseDragged/mouseUp 共用的处理函数，并验证文档和导出结果。

文本双击原位编辑、对象 8 向缩放手柄和后续高级编辑能力不在本阶段完成范围内。
