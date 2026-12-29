# Liny 2.1 通用版

[首页](../README.md) · [日常操作](Guide.md) · [连接官方客户端](Official-Clients.md) · [模型 API](Custom-API.md) · [手机控制](../Relay/README.md)

选择哪些模型、任务在哪里运行、手机怎样连接，分别由用户配置。单机使用只需安装 Liny，再选择已登录的 CLI 或填入一个能访问的模型接口。模型与手机配置都保留在使用者自己的设备上。

## 桌面与手机

| 能力 | macOS | Windows 与 Linux |
| --- | --- | --- |
| 登录识别、手动模型与目录 | 四种官方 CLI、三种 API 协议 | 四种官方 CLI、三种 API 协议 |
| Claude Code | 本机或自选 SSH 主机 | 本机 |
| 项目开发 | 独立副本、会话、差异、合并和撤回 | 独立副本、会话、差异、合并和撤回 |
| 同时比较模型 | 并行、角色、主持人协作和流程 | 按服务开启多个并行对话 |
| 手机接续 | Android、iPhone、网页 | Android、iPhone、网页 |
| 进阶工具 | MCP、定时、团队、系统交互、原生历史导入 | 2.1 未提供这些入口 |

[跨平台桌面端](../Desktop/README.md) 使用独立的 Node 主进程和隔离的中文界面。各系统按用户保存配置和会话，手机读取所连接电脑公布的能力。Windows、Linux 与 macOS 采用相同的手机报文格式和配对方式。发送任务时都使用请求编号。Android 版使用本地 WebView 和原生相机、网络、Keystore，应用资源随 APK 分发。[Android 说明](../Android/README.md) 介绍签名和构建方式。

## macOS 接入路径

| 能力 | 配置位置 | 执行与数据 |
| --- | --- | --- |
| 官方账号 | 「模型与智能体 → 官方客户端」 | 官方工具检查账号或服务状态，凭据由对应客户端持有。登录成功、认证方式、套餐、模型目录与额度分别处理。 |
| Claude Code | Claude 行的「执行位置」 | 在本机或 SSH 指定的 Mac 桌面用户下运行。两种位置共用任务协议和按用户启动的工作进程。 |
| 内置 DeepSeek | 「模型 API → DeepSeek」 | 由本机工作进程访问官方接口，保留专用余额、思考强度和历史处理。 |
| 其他 API | 「添加模型 API」 | 预设可修改。自定义服务支持任意符合对应协议的根地址、模型目录和本机无密钥接口。 |
| 手机 | 「手机控制」 | Android 和 iPhone 可通过局域网访问 Mac。两款 App 和网页也可使用自己部署的 HTTPS 中继。手机从 Mac 接收可用模型，不读取服务的 API 密钥。 |

![切换 Claude 执行位置示例](portable/host.png)

![编辑本机模型服务示例](portable/edit.png)

*图片使用示例主机和模拟模型，仅展示界面。*

## Mac 版服务配置与任务流程

1. [桌面资料库](../Client/ModelSources.swift) 保存服务 ID、名称、协议、根地址、模型列表和钥匙串条目引用。密钥按条目分开。更换地址或协议后不会把旧密钥发给新服务。新配置写入失败时保留旧配置。
2. [引擎](../Backend/engine.py) 通过私有标准输入接收 `configureAgents`。完整校验通过后，[注册表](../Backend/provider_registry.py) 更新可用能力。公开目录中的 `custom` 字段区分用户服务和随代码安装的适配器。启用状态、工具选择、Bot、协作和手机使用同一个提供商 ID。
3. 目录查询走独立的 `fetchModels` 请求。编辑过程中地址、协议或密钥改变时，界面丢弃过期结果。保存的目录决定模型菜单。目录不可用时可以手动添加模型。是否能实际回复以调用结果为准。
4. 任务开始前确定主机与接口。已派发的 Claude 任务仍向原主机取回。切换到其他主机后，不会把原主机的原生会话当成本机会话。不同提供商之间只按对话语境交接可见历史。队列中的 API 地址或协议已改变时，原请求会提示需要重新发送。
5. [本机工作进程](../Backend/localrun.py) 只通过匿名管道接收选中 API 的配置。密钥不写入任务请求文件、命令参数、公开能力或手机协议。关闭工具时只提供问答。启用工具后按模式提供项目访问、编辑、命令与 MCP。[自定义 API 实现](../Backend/custom_api.py) 负责流式输出、工具循环、引导、取消及续聊。
6. 停用服务保留配置，删除服务会移除提供商和对应钥匙串条目。历史对话仍可查看。引用已移除提供商的会话、Bot 或计划需要重新选择可用提供商。

## 从旧版升级

- 桌面应用标识 `cn.laolin.minicode`、iPhone 应用标识 `cn.laolin.minicode.ios`、桌面资料库 `~/Library/Application Support/MiniCode` 和 Claude 目录 `~/.local/share/minicode/v1` 保持不变。退出旧版本再打开新版。
- 新资料库默认使用本机 Claude。旧资料库缺少执行位置时，优先采用 `LINY_CLAUDE_HOST` 或本地 `~/.config/liny/claude-host` 中的原 SSH 地址。没有地址时显示「待设置」。可直接在界面指定原主机。SSH 别名的连接参数由 `~/.ssh/config` 管理。
- Mac 保留原 `PhoneLink.json` 的配对记录。仅存设备令牌、没有中继地址的旧版 iPhone，在「更改连接地址」粘贴原地址或再次扫码。原设备验证成功时，保留原配对和待确认请求。仅更换网络或中继时也可这样操作。解除配对会清除 iPhone 上的待确认请求和草稿。新配对无法查询原设备的回执。
- GitHub 上的 Mac 包从 2.2.2 起使用同一张自签证书，没有 Apple 公证。把 Liny 拖到「应用程序」再打开，若被系统拦下，到「系统设置 → 隐私与安全性」点「仍要打开」。之后在应用内更新，不用再确认。
- 从更早的临时签名版升级时，需要手动安装一次 2.2.2 或更新的版本。签名变化后，macOS 可能要求重新授权「屏幕与系统音频录制」「辅助功能」和钥匙串，以后的更新会沿用授权。

想核对安装包是否由本项目签名，运行下面的命令，通过时显示「一致」。

```sh
codesign --verify --deep --strict -R='certificate root = H"05d67e677785b12fafaee193e7ac90fdfe661a3b"' /Applications/Liny.app && echo 一致
```

### 2.2 接续旧记录

- 在同一个项目再次导入会打开已有副本。原平台后来补全记录时，用「指定项目导入」选另一个项目即可取得新副本。查找会读完整副本。首次向来源智能体发消息时，过长的记录只会选取一部分。切换到其他智能体或邀请协作成员时，默认只附上在 Liny 里续聊的问答节选。需要原始记录时可输入 `@` 引用导入的会话。
- 原来的草稿、附件、标签和任务继续使用。查找浮层、正文选区和用于加速显示的缓存留在内存中。关闭应用后，这几项界面状态会重置。
- 恢复协作时，Liny 根据成员各自保存的执行记录重建进度。缺少执行记录时会显示「恢复失败」，不会自动重发。
- 手机发任务、答复问题、控制目标、给成员发消息、增派成员或开始协作，未收到回执时可重试原请求，设备会沿用原编号。停止、合并、撤回、继续收取和重跑按当前状态处理。若回执丢失，先刷新查看操作结果。
- 合并或撤回中断后，Liny 先核对已写入的文件。文件已经另存或权限发生变化时，可能需要在「文件变更」里对照磁盘现状。强制退出时若缺少现场记录，重新合并和撤回都可能提示冲突。请在「差异」与「本机源码」中核对改动，保留该轮合并记录。

## 构建与验证

在项目根目录执行。打包后可以直接用归档的独立引擎做服务目录、发消息、重启续聊和删除服务的回环检查。

```sh
./tools/build.sh "$PWD/.dist/community" community
LINY_TEST_ENGINE="$PWD/.dist/community/Liny.app/Contents/Helpers/MiniEngine" ./tools/check.sh test_model_sources
./tools/archive.sh "$PWD/.dist/community/Liny.app" "$PWD/.dist/Liny-macOS.zip" community
python3 tools/export_source.py
```

`tools/build.sh` 有四种构建方式。

| 方式 | 签名 | 应用内更新 |
| --- | --- | --- |
| `community` | 临时签名，任何人都能构建 | 没有 |
| `public` | 发布到 GitHub 的包，需要维护者持有的[公开签名身份](../tools/signing.py) | 从 GitHub 发布页更新 |
| `release` | 自己电脑上的签名身份，指纹写在 `~/.config/liny/local-signing.sha1` | 从 `~/.config/liny/update.json` 里的[自建服务器](../tools/update.py)更新 |
| `debug` | 临时签名，生成独立应用标识的 LinyQA | 没有 |

应用只接受与自己签名相同的新版本。`public` 和 `release` 的包不能互相更新，换用另一种时要手动安装。

| 命令 | 验证内容 |
| --- | --- |
| `tools/check.sh` | Swift 单元与窗口、Python 引擎、Perl 工作进程语法、网页和中继。锁屏时两组读取自身窗口的测试只编译，退出码 3 表示仍需解锁后运行。 |
| `tools/check.sh test_official_clients test_transport test_model_sources test_custom_api` | 模拟登录和 CLI、目标切换、离线传输、隔离子进程、HTTP 与 HTTPS 回环。 |
| `iOS/Testing/interop.sh` | 原生手机协议、Mac 对端与局域网回环。 |
| `iOS/check.sh` | 模拟服务、跨端互通、iPhone 模拟器单元及界面测试。 |
| `iOS/package.sh` | 生成供后续签名的 iPhone 设备包，不安装到手机。 |
| `cd Desktop && npm ci && npm test` | Windows 与 Linux 公用的官方客户端、API、工作区、存储、配对及自建 HTTPS 中继。 |
| `cd Desktop && npm run test:gui` | 安装 Electron 后，在临时资料库打开桌面窗口并检查添加模型、续聊、工具、差异、合并、撤回、配对入口和深色模式。 |
| `Desktop/test/ios-peer.sh` | 使用 iPhone 实际网络代码和 Node 主机进行回环互通。 |
| `Android/check.sh --desktop` | 使用 Android 传输与二维码组件检查临时主机和已安装依赖的 Node 桌面端。 |
| `Android/build.sh` | 使用工作目录独立测试签名生成并校验 APK。 |

离线检查不能确认每个账号的套餐、余额、实际推理权限或每个兼容接口的模型特性。验收真实环境时，分别检查官方客户端登录、实际模型响应、SSH 目标、手机与 Mac 之间的网络以及自托管域名的证书。真实订阅验收脚本需要独立运行，可能使用对应账号额度。

## 源码分发

[导出脚本](../tools/export_source.py) 按[文件清单](../tools/source-files.txt)从工作目录组包，无需 Git 历史。新增模块与资源要同步更新清单。导出时会检查符号链接、文档本地引用及常见的敏感内容，仍需在分发前人工核对新增内容。源码包不附带开发者配置、个人资料库、机器证书、第三方商标图片和过往部署记录。图标缺省时客户端使用系统符号。MIT 授权见 [LICENSE](../LICENSE)。
