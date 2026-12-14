# Nc2Shell

面向 macOS 14+ 的原生 SSH 与 SFTP 客户端，品牌关联 nc2oding，交付以 Apple Silicon 为准。使用 SwiftPM、SwiftUI、AppKit、SwiftTerm 1.18.0 和系统 `/usr/bin/ssh`。保留技术栈、黑橙三栏布局及原生交互，不自写终端模拟器或 SSH 协议。功能、默认值、快捷键、已知限制及本机数据清单见 [README](README.md)。

## 架构边界

保持现有三个产品 Target。`Nc2Shell` 负责应用生命周期、用户交互和任务编排，依赖 `Nc2ShellCore` 与 `Nc2ShellAuthSupport`。Core 不依赖界面或测试夹具，保留已公开的接口。认证支持 Target 只封装 askpass 身份验证需要的系统能力。

| 应用目录 | 负责的状态和边界 |
| --- | --- |
| `Application/` | `Nc2ShellApp` 明确组装正式存储与 `SessionEnvironment`。`AppModel` 协调用户操作，`AppLifecycle` 统一判定退出条件 |
| `Connections/` | `ConnectionService` 提交配置，`CredentialManager` 管理按账户共享的认证来源及失败补偿 |
| `Workspace/` | `WorkspaceModel` 持有标签、分屏、焦点及面板偏好。复用工作区外观、原生窗口按钮和控件样式 |
| `Terminal/` | `TerminalSession` 组合 `SSHRuntime`（SSH、PTY、认证、重连）、`TerminalAdapter`（终端、查找、日志）和 `DirectoryFollower`（Shell、tmux、PWD） |
| `Files/` | `RemoteFilesModel` 组合浏览、管理及调度。`RemoteBrowserModel` 维护连接和目录修订、选择、导航与浏览状态，`RemoteFileOperations` 执行文件操作 |
| `Transfers/` | `TransferScheduler` 管理排队和并发，`TransferJob` 代表一次执行，`TransferRequest` 归还恢复占用与回调，`TransferRecoveryManager` 按顺序发布后台存储结果 |
| `Settings/` | 终端、快捷键和传输设置共享编辑草稿，取消或 Esc 丢弃改动。恢复默认只作用于当前页 |

核心目录在 `Sources/Nc2ShellCore/`。`Connections/` 和 `Settings/` 管理账户身份、校验、配置修订与持久化。`SSH/` 统一参数，`Shell/` 负责启动集成、目录报告和上下文核验。`SFTP/` 的 `SFTPClient` 保留公开入口，`SFTPTransport` 独占请求通道，`RemoteFileSystem` 处理远端文件操作。`Transfers/` 的 `TransferEngine` 统一上传下载、冲突、暂存校验及安装。`Recovery/` 维护任务描述、检查点、锁和清理证据。

让状态由其所有者维护。界面观察实际需要的对象，使用结构化进度、阶段和错误，禁止反向解析中文提示。阻塞 I/O 和协议处理不要占用主线程。排队、测试、Finder 和续传使用相同的持久化任务路径，避免为测试另建执行分支。

## 安全与数据保护

- 不自动连接真实服务器，不读取用户私钥内容，不修改 SSH 配置或远端启动文件，不中断已有会话。测试使用合成资料和隔离回环服务。连接地址、用户名、收藏、路径、日志、截图和恢复任务均按私人资料处理。
- SSH 参数用独立 argv，远端命令和路径必须安全引用。保留主机密钥校验、用户 SSH 配置与代理语义。密码不进配置、日志、命令参数或环境值。自动填入只走 OpenSSH askpass，标准密码限一次，禁用 keyboard-interactive。保留手动认证入口。
- askpass 在初始化 UI 之前分流。私有 Unix socket 同时核验 peer PID/UID、SSH 父进程、helper 路径与签名或 cdhash。凭据一次消费，认证完成和断线销毁 broker。不要信任任意继承环境的进程。
- 凭据按连接 ID、主机、端口、用户名绑定。改名保留，换账户不复用。临时密码只放内存，记住后以实际提示时的 Keychain 为准。新旧标签的下次重连、分屏共享同一来源，不重建在途 broker。编辑留空保留同账户密码，清除记住的凭据需要明确确认。
- 配置提交先校验全部输入及文件修订，再原子写入。连接与凭据只补偿已成功的步骤。两份设置都写入成功后才应用，第二份失败回滚第一份。遇到外部修改、损坏或不可读时停止覆盖并报告，补偿失败应明确提示。
- 保护 `~/Library/Application Support/Nc2Shell/`、Keychain、真实下载和服务器数据。不要删除配置来修复读取错误。不要把测试、Demo 或历史包清理扩展到这些位置。

## 必须保持的行为

### 连接、终端与目录

- 侧栏单击选中，双击连接。连接中或重连时按配置 ID 阻止重复入口和动作，其他配置不受影响。保存并连接只在配置和凭据成功提交后打开会话。关闭连接按配置收起全部标签、窗格和待重连，涉及活动会话时统一确认。
- 每窗格独立 TerminalView、PTY、进程、ControlMaster socket 与临时目录。认证成功才显示已连接。等待时允许在终端操作、取消或重试。旧进程、终端、请求及日志回调不得污染新会话。切换标签、焦点、分屏或设置时保持终端身份。
- 每标签最多两窗格，各自保留目录和传输状态，文件面板跟随焦点。左右分屏首次进入收起两栏，退出恢复。标签聚合状态按失败、连接中或重连中、已连接、断开排序。保留辅助功能角色、窗口拖动和双击最大化行为。
- 自动重连默认关闭。仅已认证进程非主动退出、正常回收状态为 255、输出收尾完整时，3 秒后尝试一次。预检须限制进程组、时间和输出。代理、Match 或无法确认时转手动，不得去掉代理直连。不重放命令、自动续传或重开日志，只保留纯文字旧输出。
- 查找复用 SwiftTerm。调整字号保留终端模式、滚动区域及光标，升级依赖时复核 `SessionTerminalView` 对 softReset 的处理。备用屏幕期间延后回滚容量调整。普通 Ctrl 留给终端，录制快捷键需包含 ⌘，校验重复和系统保留组合。
- 禁止远端 OSC52 读写剪贴板。日志仅认证成功后手动独占创建，过滤控制序列，不记录键盘输入，提示回显风险。自然退出先等 PTY 收尾，子进程退出后 5 秒无新字节且未 EOF 要提示可能缺尾。停止后等写入结束再完成收尾。
- 只跟随已核实的 PWD 和上下文，不猜 cd，不向交互输入注入探测命令。Bash、Zsh、Fish 在启动时临时集成，失败仍保留普通终端。短提示符不改变真实路径。
- 只读观察原 Shell 或同账户、同服务器默认 tmux。嵌套 SSH、身份切换、前台程序和无法确认的环境暂缓跟随。保持手动浏览和用户暂停。列表响应核对连接及请求，规范路径别名不重复刷新，不覆盖未提交路径草稿。相对路径以已验证面板目录为基准，保留路径成分与空格，由服务器解析。

### 文件与传输

- SFTP v3 使用已认证 ControlMaster。子通道禁止回退新登录，保留 BatchMode 与 ProxyCommand=false。协议错序或报文异常后废弃通道，文件失败不破坏终端。名称和路径身份按 UTF-8 字节比较，显示、搜索及保守路径预约各用自己的规则。不能安全区分的同形路径停止处理。
- 选择、拖放、弹窗和确认捕获连接、目录修订、来源与目标，执行前复核。刷新、目录往返均使旧确认失效。拖入全部读取成功后上传到捕获目录。Finder 拖出只在兑现时下载到系统给定目标，首次兑现及恢复登记检查修订号，每个回调恰好一次。
- 拒绝空名、`.`、`..`、斜杠及 NUL。删除和替换目录显示完整范围、不可撤销提示并默认取消。修改前复核可观察的类型、大小和时间。递归使用 LSTAT，不跟随链接。只删除目录内的链接本身。失败停止本批，不回滚已完成项目。搜索另用通道，固定已验证根，限制 1,000 项和 64 层。
- 冲突支持覆盖、跳过、保留两份、取消本批，目录另有合并与整目录替换。选择只在本批同类型复用。全应用一次一个冲突框，失焦时仍附着工作区。Esc 与取消必须停止本批。覆盖先写隐藏暂存，再备份和安装。失败尽量还原，结果未知时保留并报告位置。
- 同服务器复制流式读写，移动使用 RENAME，跨文件系统失败不退化为复制再删。拒绝自身、子目录、覆盖祖先、规范路径别名绕过、符号链接和特殊文件。SFTP v3 无对象锁和事务，不承诺识别所有外部替换。
- 每会话默认并发 2 项，可设 1–4。任务独立通道，批内顺序处理。暂停占位置，降低上限不终止活动项。全局路径预约覆盖父子路径、名称族和暂存，来源只读可共享，远端不按服务器分区，文件管理全局独占。
- 上传和下载分别全局限速，0 不限。32 KiB 块、最多 16 个在途请求，按 ID 匹配，补齐短读。只记录连续确认的数据。未知总量或溢出不当零，提交前最多 99%。复用字节不计实时速度，暂停、统计、冲突及停滞不估算 ETA。
- 权限编辑只改单个普通文件或目录 rwx 并保留已有特殊位，SETSTAT 后读回。属性保留默认关闭，按任务捕获 0777 权限与秒级 mtime，安装后子项优先。跳过项和合并的已有目录不主动修改。失败保留内容，续传只补未完成属性，不放宽权限。
- 取消、断线和退出须等实际异步工作返回。释放路径、恢复占用和 Finder 回调不能早于收尾。关闭窗口和退出还要等待日志、文件管理、传输与检查点，不提前回复退出。

### 恢复与清理

- 任务 ID 与每次执行 ID 分开，历史失败不重复计入待处理。重启只列待恢复任务，需手动连接和续传，绑定原账户，多窗格互斥。Finder 恢复重确认原目标后转普通下载。
- 新任务先原子写入空检查点，再发布含 `requiresCheckpoint: true` 的 `task.json`。普通检查点 v1，清理意图 v2，启用属性 v3。新任务检查点丢失立即停止。旧普通记录缺字段时兼容首次执行没有检查点，旧属性任务仍需 v3。旧版应用不理解新标记，不依赖降级客户端实施该保护。
- 首次执行在已有检查点中绑定整批规范路径。上传核对本地来源摘要和远端已存前缀，下载核对来源属性、目录成员、本地前缀与远端边界。完成和跳过项复用前复验。未知属性不能据此恢复。检查本地暂存的设备、inode、类型、单链接和内容摘要，不按长度接受未确认尾部。
- 按 metadata → checkpoint 顺序锁定，不能替换锁 inode。锁只保护恢复资料。成功或移除记录只移除任务描述，清空历史不动未结束任务和恢复数据。
- 清理前只读核对并预览，确认后持久化放弃标记与删除意图，逐项复验。只清理能证明归属的暂存。安装结果未知、备份、链接或内容变化均保留。不按 `.nc2shell-*` 前缀扫描删除。孤立检查点只处理规范 UUID 目录下无 `task.json` 的本机资料，不访问服务器，保留目录及锁文件。

## 开发与测试

- 在 Nc 的本机执行 shell 前先读 `~/.codex/RTK.md`。同一会话内容未变无需重复读取。命令以 `rtk` 开头，通用命令用 `rtk proxy`。先定位真实行为，修复先复现，按影响范围回归。中文注释解释原因，不写占位或无关重构。
- 普通测试执行 `rtk proxy bash scripts/swift.sh test`。SwiftPM 默认保留沙箱。外层工具禁止嵌套 `sandbox-exec` 时优先在获准的宿主环境运行。仅在明确需要时可为单次离线测试追加 `--disable-sandbox`，不要作为项目默认值。
- `Tests/Nc2ShellTests/TestEnvironment.swift` 提供 `makeTestEnvironment` 和 `makeTestApp`。测试显式注入临时存储，默认禁止访问 Keychain 和真实服务器。专门的钥匙串测试只允许随机测试条目并收尾清除。`LoopbackFixture.swift` 共用回环连接、SSH 参数与条件等待。不要用固定延时替代可观察的状态。
- 缺少 Python 环境时在 `work/ssh-test-venv` 建虚拟环境并安装 Paramiko。隔离 Fish/tmux 的准备脚本及来源记录在 `work/prepare-shell-tools.py` 和 `work/shell-test-tools/manifest.json`。以上本机依赖不随源码发布。回环脚本只使用 `127.0.0.1`、独立临时凭据和 `work/nc2shell-ssh-*`。
- 认证变更先构建最新签名应用，再做真实 askpass 回归。下列命令末尾可加 `--filter 'TestClass|OtherClass'`。缺少夹具或可选工具的跳过项单列。

```bash
rtk proxy env \
  NC2SHELL_TEST_ASKPASS_EXECUTABLE="$PWD/dist/Nc2Shell.app/Contents/MacOS/Nc2Shell" \
  NC2SHELL_TEST_FISH="$PWD/work/shell-test-tools/opt/fish/bin/fish" \
  NC2SHELL_TEST_TMUX="$PWD/work/shell-test-tools/opt/tmux/bin/tmux" \
  NC2SHELL_TEST_TERMINFO="$PWD/work/shell-test-tools/opt/ncurses/share/terminfo" \
  work/ssh-test-venv/bin/python scripts/integration-smoke.py
```

UI 验收使用当前环境的 CUA、隔离配置、真实 TerminalView 与原生文件列表。不要使用 AppleScript 或模拟事件替代可用的 CUA。区分自动测试与手动操作。未检查的 Finder 跨窗口手势、输入法、VoiceOver、真实服务器等明确说明。详细验证记录、历史资料和本机差异放 `work/`，不在本文件逐版累加。

## 打包、安装与产物

- `rtk proxy bash scripts/build-app.sh` 只生成 `dist/Nc2Shell.app`。版本唯一来源为脚本的 Bundle 字段，界面从 Bundle 读取。`rtk proxy python3 scripts/test-build-app.py` 在临时目录验证打包、版本格式、签名与许可证。发布还需核对真实产物的 arm64、版本、严格签名和资源。当前为本机 ad-hoc 签名，未公证。
- 正式安装位置是 `/Applications/Nc2Shell.app`。构建不等于安装。更新前检查活动会话和传输，先正常退出再替换，涉及中断先由 Nc 决定。核对安装内容、启动版本及应用关联。文档和清理不升版本、不重装，不额外生成 ZIP、DMG、PKG。
- 保留当前应用、源码、测试、图标、测试依赖和可追溯记录。交付后清理本次临时 QA 应用、一次性夹具、旧 `.build/app-package-*` 及无用中间产物。先核对来源、精确路径、依赖、进程和回环监听，优先移入废纸篓并保留清单，不清空废纸篓。异常退出后实际检查残留。

## Git 与协作

- 默认分支 `main`。提交前检查状态与相关 diff，只暂存本次文件。消息用 `[ai] <type>(<scope>): <中文主题>`，scope 可省略，type 限 feat、fix、refactor、docs、style、test、chore，单行不超过 72 字符。
- 使用临时分支时，先合入本地 main，经授权推送 main 到 origin 后再清理已合并临时分支，包含远端同名临时分支。首次提交和公开推送前核对仓库、公开范围、作者、邮箱及历史敏感信息。
- Git 只纳入可公开源码、测试、脚本、当前图标、包清单和文档。不要强制添加构建产物、用户资料、环境配置或 IDE 与助手状态。保留 [MIT 许可证](LICENSE) 全文和 `Copyright (c) 2026 Nc` 署名，第三方许可证及归属要求独立保留。
