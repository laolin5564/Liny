# 用 Liny 修一次「返回列表」

[首页](../README.md) · [离线图文导览](https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Guide.zip) · [下载应用](https://github.com/laolin5564/Liny/releases/tag/v2.1.1) · [练习源码](../examples/star-notes) · [English](#english)

**试着抓住一个普通点击测试发现不了的 bug。** 搜索「观星」，打开第三条笔记。返回列表时，搜索词和位置一起丢了。两份修复在这个步骤上都能过关。可要是用户把正在看的笔记删了呢？

![星图笔记练习。搜索观星，打开第三篇，再回到列表。](showcase/star-notes.webp)

这是随主分支提供的独立网页练习，重现首页示例里的交互。首页的 Swift 界面用三位成员讲解流程。这里缩小成一个 JavaScript 函数和两个固定候选，便于自己跑一遍。只需桌面版 Liny、浏览器与 Node.js 22.14 或更高版本，无需下载模型、配置密钥或安装 npm 依赖。

## 先复现

想直接体验，可以[下载导览包](https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Guide.zip)，解压后打开 `Liny.html`，点「星图练习」。切换原始版本、A、B，再选择「原笔记已删除」，看三种返回值。页面内的练习只需要浏览器。

要在 Liny 里修改真实文件，可以使用同一个导览包，或[下载当前主分支 ZIP](https://github.com/laolin5564/Liny/archive/refs/heads/main.zip)，解压后进入能看到 `examples` 的目录。也可直接克隆仓库。2.1.1 发布页上的小演示包只含 [Hello 练习](../examples/README.md)。

1. 双击 [examples/star-notes/index.html](../examples/star-notes/index.html)。在搜索框输入 `观星`，打开第三条「猎户座腰带下的微光」，用页面里的返回按钮回到列表。
2. 在源码根目录运行 `node examples/star-notes/verify.mjs`。初始版本会报 **0/3** 并以状态码 `1` 退出。这就是要修的问题。
3. 在同一目录启动本地示例服务，保持这个终端打开。

```sh
node examples/contest.mjs
```

服务只监听 `127.0.0.1:19982`。它按预设脚本返回两种不同的修改建议，不做推理。Liny 负责在工作副本里读文件、执行替换、展示差异和合并。你可以直接检查[服务脚本](../examples/contest.mjs)、[待修改函数](../examples/star-notes/navigation.js)和[验收用例](../examples/star-notes/verify.mjs)。

## 给 Liny 添加这两个候选

按 **⌥⌘A**（Mac）或 **Ctrl + ,**（Windows / Linux）。点「添加模型 API → 自定义模型 API」，填好下面几项。

| 字段 | 值 |
| --- | --- |
| 提供商 ID | `notes-demo` |
| 显示名称 | 星图练习 |
| API 地址 | `http://127.0.0.1:19982/v1` |
| API 协议 | OpenAI Chat Completions |
| 密钥 | 留空 |
| 项目工具 | 开启 |
| 获取可用模型 | 勾选 `notes-a` 和 `notes-b`，创建并启用 |

按 **⌘O** 或 **Ctrl + O**，只打开 **`examples/star-notes` 这个文件夹**。在项目根部应该能直接看到 `navigation.js`、`verify.mjs` 和 `index.html`。请把下面一句连同句号作为任务发出，固定脚本按原句匹配。

```text
修复星图笔记返回列表时丢失搜索词和位置的问题。
```

### 用会话树和手机分别验收两条路线

当前开发源码里的星图笔记带有一个[技能](../examples/star-notes/.liny/skills/restore/SKILL.md)和一个[工作流](../examples/star-notes/.liny/workflows/navigation.json)。沿用上面的本地服务与模型配置。练习使用两个固定回复的模型，文件操作和测试由 Liny 实际执行。

1. 打开 `examples/star-notes`，点「工作流」，找到「返回列表回归测试」，打开「文件改动后自动运行」。为方便保留两个候选，选择手动合并。
2. 在新对话选 `notes-a` 和「问答」，发送「先看返回列表的问题」。示例服务会回复练习提示。从这轮新建分支，重命名为「保留原位置」。
3. 在已配对的手机上打开这个分支，选 `notes-a` 和「编辑」，确认使用手动合并。点「技能」或「技能与模板」，选择 `/skill:restore`，点「填入草稿」。可以另加关注点，保留首句，发送。
4. 回到桌面会话树，从最初那一轮再分支，命名为「处理已删除笔记」。这次用 `notes-b` 重复上一步。也可在电脑输入 `/skill:restore` 后按 **Tab** 填入。
5. 在 Mac 会话树选择第一个分支点「对比」，或在 Windows、Linux 的第一个分支打开会话树，选择第二个分支。两边都改了 `navigation.js`。A 的工作流退出码为 1，输出为 2/3。B 退出码为 0，输出为 3/3。在写回项目之前，原文件仍是初始版本。打开 B 的差异，查看处理笔记删除和空列表的代码。

### Mac 上同时验收

1. 把任务放进草稿，按 **⇧⌘T**，选「方案竞赛」。例如套用「双人方案竞赛」。
2. 两行都选「星图练习」，第一行用 `notes-a`，第二行用 `notes-b`，都选「编辑」。需要分工时可分别填写「方案 A」和「方案 B」。
3. 验收命令填 `node verify.mjs`。发送后打开「竞赛结果」。两份候选从同一份文件开工，各自在临时目录执行命令。
4. 打开每份验收记录，先看哪个用例失败，再点开差异。在采纳前，终端里重跑 `node examples/star-notes/verify.mjs` 仍是 0/3。
5. 点「采纳」写入通过的那份，重新运行上面的命令。现在是 3/3。刷新浏览器，重复开头的操作，第三条应回到列表的第一行。最后试试「撤回」，再验收会恢复到 0/3。

如果 Mac 从图形界面找不到 Node，可在终端运行 `command -v node`，将得到的绝对路径写进验收命令。含空格的路径要加引号。

### Windows 或 Linux 上逐份验收

1. 选 `notes-a` 和「编辑」，关闭「自动合并」，发送上面那句话。打开文件变更，点「合并」。
2. 另开终端进入 `examples/star-notes`，执行 `node verify.mjs`。应为 2/3。点「撤回」，确认回到 0/3。
3. 在同一对话切换到 `notes-b`，再次发送原句，查看差异并合并。再运行一次验收，应为 3/3。刷新网页检查列表。要重来，撤回即可。

![Ubuntu 上依次调用两个固定候选，打开第二份修改的差异](showcase/star-diff.webp)

**为什么 A 看起来没问题？** A 记住搜索词和笔记 ID，刚好能应付最常见的返回操作。B 多检查了一件事，原笔记还在不在当前结果里。若已删除，B 选第一条。若列表为空，B 取消定位。

| 版本 | 搜索词 | 原条目与顺序变化 | 删除与空结果 | 退出码 |
| --- | --- | --- | --- | --- |
| 初始 | 失败 | 失败 | 失败 | 1 |
| A | 通过 | 通过 | 失败 | 1 |
| B | 通过 | 通过 | 通过 | 0 |

这里的三项检查只覆盖列表状态函数。页面的实际滚动位置和大字号效果还要打开浏览器看。用完按 **Ctrl + C** 停止本地服务。若要换成自己的模型，可以重新取一份初始文件，在任务里规定「只改 `navigation.js`，保留原测试」。这时结果取决于模型，调用使用相应账号的额度。

---

## 让成员接力

下面的操作使用 Mac 和你自己配置的模型。两个固定脚本只响应练习里的指定任务。把示例文件名换成你的项目路径，按需要选择「问答」「编辑」或「开发」。

### 希望拿到一份改动

在项目对话里点「协作」。把测试和实现交给不同的人，再安排一位只读评审。给每位成员填写分工和计划改动的路径，例如下面这样。

| 成员 | 分工 | 开始条件 |
| --- | --- | --- |
| 实现 | 按 ID 恢复位置，改 `navigation.js` | 并行开始 |
| 测试 | 加一条切换搜索词后原位置失效的回归，改 `verify.mjs` | 并行开始 |
| 复核 | 检查两个改动合起来后是否还能复现问题 | 勾选前两位作为前置成员 |

![Mac 原对话中的成员进度、定向消息和文件批注](showcase/crew.webp)

点成员旁的「并行开始」选择前置成员。路径用于沟通和提醒重叠，实际改动以文件差异为准。前置成员成功后，评审能收到他们的改动。某人失败时，依赖他的分支会注明原因，独立分支可以继续。

运行时点「发消息」，给一个人补一句「请保留我刚加的空状态样式」。结束后点「追问这位成员」，或在主对话里说「再问问它们，哪条测试最容易漏？」成员卡里的「已汇入」表示进入主持人的副本。要判断原件有没有变化，继续看主持人的文件状态。

### 希望留下每个人的独立对话

按 **⇧⌘T**，从「先做后评」或「顺序接力」开始。接力传递上游答复和待合并文本差异，后续成员开工时再按当时磁盘内容取副本。如果想让几位实现者严格使用同一份起点，选「方案竞赛」。

复核者说「逻辑正确」和在候选目录实际跑过测试有不同的依据。前者看答复，后者查命令、输出和退出码。汇总后有人重跑，可按提示更新复核再重新汇总。[团队故障与恢复](TeamWorkflow.md#某一步停了怎么办)

## 把验收交给命令

在普通项目对话里选「编辑」或「开发」，开启「持续目标」。它可以包含原对话的协作成员，不能与独立会话的团队流程同时使用。把目标和验收命令分别填入对应位置。

> 修复返回后列表跳到顶部的问题。保留已有测试，覆盖大字号和原笔记删除的情况。如果验收未通过，请解释失败原因，再继续修。

验收命令用项目已有且能在临时副本中运行的命令。上面的练习可用 `node verify.mjs`。常规项目可用团队已经在跑的测试。Mac 在独立目录里执行命令，外部服务和被排除的依赖仍须实际可用。

| 看到的状态 | 下一步 |
| --- | --- |
| 验收未通过 | 查看是哪一条用例和哪个退出码。可接续的失败会把已有成果交给下一轮。 |
| 等待处理 | 命令不存在或缺少权限时检查环境。需要时补充说明，再继续目标。 |
| 本轮后暂停 | 当前工作收尾后再决定是否继续。已完成的轮次仍然能打开。 |
| 验收通过，待合并 | 测试跑过的是候选副本。查看差异，手动合并后项目文件才变化。 |
| 需要确认真实效果 | 用 **⇧⌘E** 打开已更新的页面，点选有问题的元素，附样式和截图发回。 |

要算这次协作到底花了多少时间，打开「对照本组 → 用量与耗时」。启动前包括排队和等待前序。启动后包括执行、收取与处理结果。再按 **⇧⌘U** 切到「本机用量」，看不同项目和模型的变化。图中统计为演示数据。

<p align="center">
  <a href="showcase/timing.webp"><img src="showcase/timing.webp" width="41%" alt="本组每次任务的时间、输入、输出和缓存"></a>
  <a href="showcase/usage.webp"><img src="showcase/usage.webp" width="54%" alt="最近七天按模型汇总的用量和每天趋势"></a>
</p>

## 从手机处理待办

电脑按 **⇧⌘M** 或 **Ctrl + Shift + M**，打开手机连接。设备能互访时，选局域网直连。扫码以后，手机用的是电脑上的项目和模型。电脑需要保持唤醒。换网络时，先看 [Android](../Android/README.md) 或 [iPhone](../iOS/README.md) 的地址迁移说明。

<p align="center">
  <a href="showcase/iphone-approval.webp"><img src="showcase/iphone-approval.webp" width="30%" alt="iPhone 对话中处理 Codex 提出的命令批准请求"></a>
  <a href="showcase/iphone-conversation.webp"><img src="showcase/iphone-conversation.webp" width="30%" alt="iPhone 查看三项验收与待合并文件"></a>
  <a href="showcase/android-changes.webp"><img src="showcase/android-changes.webp" width="30%" alt="Android 上查看 NoteList.swift 的文件差异"></a>
</p>

- **临时补一个要求**　选原对话。正在做的任务支持引导时，可以直接补要求。想让某位成员回答，用成员卡里的追问入口。
- **回复批准请求**　Mac 上的 Codex 使用「请求批准」时，手机可以查看需要批准的操作并回答。工作模式和 Codex 权限分开设置。
- **采纳某一份实现**　在已配对 Mac 的手机上打开竞赛，先看命令和差异，再选候选。要在手机端另开竞赛，先在 Mac 保存带验收命令的分工模板。
- **明天接着做**　回到项目的「进展」查看更正、已完成事项和待验收项。用 `@` 指向这次失败的验收记录，问另一位模型「哪些边界条件还没覆盖？」选中的片段在发送时固定下来。

## English

The [offline guide](https://github.com/laolin5564/Liny/releases/download/v2.1.0/Liny-2.1.0-Guide.zip) includes the exercise. Open `Liny.html` to try it in your browser. To run it in Liny, use the included `examples` directory or [download the current branch](https://github.com/laolin5564/Liny/archive/refs/heads/main.zip) and extract it. This exercise is separate from the small v2.1.1 Hello demo. It uses a local scripted provider with two fixed patches. It requires Node.js 22.14+ and no provider key.

1. Open `examples/star-notes/index.html` in a browser. Search for `观星`, select the third result, then go back inside the page. The search and position disappear.
2. From the source root, run `node examples/star-notes/verify.mjs`. Expect **0/3** and exit code 1. Start `node examples/contest.mjs` and leave it running.
3. Add a custom **OpenAI Chat Completions** API in Liny. Use `notes-demo` for the ID and `http://127.0.0.1:19982/v1` for the URL. Leave the key blank, enable project tools, fetch and select both models.
4. Open only the `examples/star-notes` directory in Liny. Use **编辑** (edit). Send the exact sentence below, including the final punctuation.

```text
修复星图笔记返回列表时丢失搜索词和位置的问题。
```

**Mac** — Put the sentence in your draft, press **⇧⌘T** and select **方案竞赛**. Use `notes-a` and `notes-b` from the same provider as two candidates. Enter `node verify.mjs` as the verification command. Send the task. A passes two checks. B also handles a deleted note and an empty list. Apply B with **采纳**.

**Windows / Linux** — Turn off auto-merge. Try A, apply it, run `node verify.mjs` inside the exercise directory, then undo the patch. Switch to B and repeat. Expect 2/3 for A and 3/3 for B.

Refresh the page to check the actual scroll position. The function tests alone cannot check the browser layout. Undoing B restores the original behavior. Stop the local server with **Ctrl + C**.

[Back to the English README](../README.en.md) · [回到中文首页](../README.md)
