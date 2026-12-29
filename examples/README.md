# 让 Liny 把 Hello 改成中文

[下载演示包](https://github.com/laolin5564/Liny/releases/download/v2.2.2/Liny-2.2.2-Demo.zip) · [桌面安装包](https://github.com/laolin5564/Liny/releases/tag/v2.2.2) · [English](#english)

演示用两个名字模拟两种模型。回复来自本地脚本，文件操作由你安装的 Liny 执行。你能在编辑器里观察合并前后的文件内容，也能在 [demo.mjs](demo.mjs) 里看到每个工具调用是怎么提出的。

## 启动接口

装好 Node.js 22.14 或更高版本。在解压出来的目录或源码根目录中打开终端，确认这里能看到 `examples` 文件夹，然后运行

```sh
node examples/demo.mjs
```

看到 `http://127.0.0.1:19981/v1` 后保持终端打开。服务只监听这台电脑，使用 Node.js 内置模块。演示本身不需要密钥、模型下载或外部推理服务。

## 在桌面版添加服务

Mac 按 **⌥⌘A**，Windows 或 Linux 按 **Ctrl + ,**。点「添加模型 API → 自定义模型 API」。

| 字段 | 填写内容 |
| --- | --- |
| 提供商 ID | `demo` |
| 显示名称 | 本地演示 |
| API 地址 | `http://127.0.0.1:19981/v1` |
| API 协议 | OpenAI Chat Completions |
| API 密钥 | 留空 |
| 项目工具 | 开启 |

点「获取可用模型」，选中 `demo-chat` 和 `demo-code`。点「创建并启用」，回到输入框选择本地演示。

<details>
<summary>查看桌面版中的模型目录</summary>

![本机演示目录中选中的 demo-chat 与 demo-code](../docs/showcase/catalog.png)

</details>

## 跑完两轮对话

1. 按 **⌘O** 或 **Ctrl + O**，只打开 [hello](hello/) 文件夹。项目名应为 `hello`，里面有一份 [hello.txt](hello/hello.txt)。
2. 选 `demo-chat`，把模式切到「问答」。复制下面第一句并发送，保留标点。

```text
这个项目里有什么文件？
```

Liny 读取 `hello.txt`，你会在回复里看到 `Hello`。现在就在这条对话里切到 `demo-code`，把模式切到「编辑」。Mac 选「查看差异后手动合并」，Windows 和 Linux 取消勾选「自动合并」。发送第二句。

```text
把问候语改成中文。
```

![从读文件的 demo-chat 切到编辑文件的 demo-code，变更正在等待合并](../docs/showcase/preview.png)

点「查看差异」或「1 个文件有变化」。这时磁盘上的原文件仍然写着 `Hello`。

![hello.txt 的一行修改](../docs/showcase/diff.png)

关掉差异窗口并点「合并」。在编辑器里重新打开 `hello.txt`，现在是 `你好，世界！`。回到 Liny 点「撤回」，文件会恢复成原来的内容。

## 结束或重试

- 界面提示缺少工具时，检查顶部项目名是否为 `hello`，再确认已开启项目工具并选对工作模式。
- 脚本只处理上述两句话，改写前会核对文件是否只有一行 `Hello` 并以换行结尾。重复演示前可以点「撤回」，或重新解压示例目录。
- 终端按 **Ctrl + C** 结束服务。可以在 Liny 的模型设置里停用或删除「本地演示」。

## English

Run `node examples/demo.mjs` in the extracted folder with Node.js 22.14+. Keep the terminal open. This is a local scripted API. Liny performs the actual reads, writes, diff, merge and undo.

1. Open **模型与智能体** with **⌥⌘A** or **Ctrl + ,**. Select **添加模型 API → 自定义模型 API**. Use `demo` as the ID, `Local demo` as the name, `http://127.0.0.1:19981/v1` as the OpenAI Chat Completions base URL and no API key. Keep tools enabled.
2. Click **获取可用模型**, select both models, then click **创建并启用**. Open only the `examples/hello` folder in Liny.
3. Select `demo-chat` in **问答** (ask) mode and send `这个项目里有什么文件？` exactly as written.
4. Switch to `demo-code` and **编辑** (edit) in the same chat. Disable **自动合并** (auto-merge). Send `把问候语改成中文。`
5. Inspect the diff, click **合并** (apply) and reopen `hello.txt`. Click **撤回** (undo) to restore `Hello`. Press **Ctrl + C** in the terminal to shut down the demo.
