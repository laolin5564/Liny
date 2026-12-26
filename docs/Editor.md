# 输入框和图片附件

在输入区按回车发送。运行中的任务能接收引导时，按回车引导当前任务，按 ⌘↩ 排队。按 Shift + 回车或 Option + 回车换行。中文输入法正在选字时，回车交给系统输入法。可以直接粘贴代码、截图和 Finder 文件，也可以把文件拖进输入区。输入框会随内容增高，超过 184 pt 后可在框内滚动。

## 接入会话

`PromptEditor` 使用 SwiftUI 的文本和高度绑定，外层控制占位文本、边距和附件预览。高度初值设为 44。给编辑器加 `.id(sessionID)`，让两条内容相同的草稿也拥有独立的撤销记录。占位文字应使用 `.allowsHitTesting(false)`，避免遮挡输入框。

```swift
PromptEditor(
    text: $draft,
    height: $editorHeight,
    focusID: focusID,
    onSend: send,
    onImages: addImageData,
    onFiles: addFileURLs
)
.id(sessionID)
.frame(height: editorHeight)
```

引导可用时，父层将 `onSend` 绑定到指定任务，另传 `onQueue` 处理 ⌘↩。任务已结束或切换对话时，不能把原来的引导发给新的任务。

编辑器首次出现或 `focusID` 变化时请求焦点。普通的状态刷新会保留选区、输入法候选和当前焦点。发送后由父层根据实际发送结果决定何时清空草稿。外部替换草稿会重置本输入框的撤销记录。

## 附件

- `onImages` 收到剪贴板或拖放提供的图片数据。每个项目只取一种格式。
- `onFiles` 收到本地文件 URL，包括 Finder 中的图片。一个项目同时带有文件位置和预览图时，只取文件位置。由父层按文件类型处理。
- 图片转换调用 `try ImagePayload.prepare(data)`。建议在后台执行。返回的 `ext` 为 `png` 或 `jpg`，分别对应 `image/png` 和 `image/jpeg`。多帧图像取主图。
- 本客户端按单图原始字节 5,000,000 以内和长边 2,000 像素以内准备附件。符合目标且方向正常的 PNG 和 JPEG 保留原始数据。其他图片按方向信息旋转、等比缩放。截图优先用 PNG，较大的不透明图片可用 JPEG 保留分辨率，带透明像素的图片保留透明通道。

## 独立验证

在仓库根目录执行。测试使用隐藏窗口、临时剪贴板、模拟拖放和合成图片，不读写用户的系统剪贴板，不连接远端。

```sh
testDir="$(mktemp -d)"
swiftc -swift-version 5 -target arm64-apple-macosx14.0 \
  -warnings-as-errors -parse-as-library -O -D EDITOR_TESTS \
  Client/PromptEditor.swift Client/ImagePayload.swift Tests/EditorTests.swift \
  -o "$testDir/EditorTests"
"$testDir/EditorTests"
```

覆盖原生选区、标记文本、回车发送与换行、局部撤销、SwiftUI 会话切换、输入框宽高、混合附件粘贴和拖放，以及图片格式、旋转方向、透明度和损坏数据。输入法用 AppKit 的标记文本接口模拟，实际候选词和系统快捷键由 macOS 处理。
