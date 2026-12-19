<p align="right"><a href="README.md">English</a> · <a href="README.zh-TW.md">繁體中文</a> · <b>简体中文</b> · <a href="README.ja.md">日本語</a> · <a href="README.ko.md">한국어</a></p>

<p align="center"><img src="assets/cover.png" width="100%" alt="Tally 从屏幕右侧展开，九个示例会话中有一个待回复。"></p>

<p align="center">哪个项目在等你回复，Claude 和 Codex 还剩多少额度，移到屏幕边缘就能看到。</p>

<p align="center">
  <a href="https://github.com/jettoai/tally/releases/latest/download/Tally.dmg"><img src="assets/download-macos-zh-CN.svg" alt="下载 macOS 版" width="218"></a>
  <br><sub>免费 · macOS 14 及以上版本 · <a href="#安装">安装说明</a> · <a href="#headless">Rust CLI</a> · <a href="#agent">让 Agent 安装</a> · <a href="https://github.com/jettoai/tally/releases">版本说明</a></sub>
</p>

## 每个项目一行，待回复优先

把面板拖到屏幕顶部或底部时，图标会横向排列，贴到左右两侧时则纵向排列。将鼠标移到用量环上可查看各账号余额，移到终端图标上可并排查看 Claude 和 Codex 的状态。点击会话即可返回对话。

<p align="center">
  <img src="assets/readme/accounts.png" width="960" alt="四种停靠位置的示例。左上从顶部向下展开，右上从底部向上展开，下排分别从左右两侧展开。">
</p>

<details>
<summary>查看完整用量面板（示例数据）</summary>

<p align="center">
  <img src="assets/readme/usage.png" width="452" alt="查看完整用量面板（示例数据）">
</p>

</details>

## 手动选择账号，或交给智能选择

手动模式可指定账号，智能选择会在启动时根据剩余额度和重置时间选择账号。Tally 通过官方 CLI 只读查询你自己的付费订阅用量。

```sh
ty claude
ty codex
```

<a id="headless"></a>

## 不开 App，也能用 Rust CLI

在 Mac 上安装 [Tally](#cli-setup) 后，即使菜单栏 App 没有运行，也能在终端列出托管会话、检查 Agent 集成、验证本地 Hook 配置。

```sh
ty ls --json
ty doctor --json
ty hooks check
```

脚本可以直接读取 `ty ls --json` 返回的 `windows` 数组。运行 `ty --skill` 可获取供 Claude Code 和 Codex 使用的命令指南。

目前 Rust CLI 随 macOS 版 Tally.app 提供。需要最新额度或智能选择账号时，请让 App 在后台运行。

## 定制自己的工作流

13 个会话共用一个 Claude 账号。额度降到 10% 时，让自己的脚本只提醒一次，所有会话都保持安静。

创建脚本后，用以下内容创建 `~/.tally/hooks.json`；如果文件已存在，就把这个对象加入它的 `hooks` 数组。 [配置指南和可运行示例](docs/local-hooks.md)

```json
{"hooks":[{"on":"account.low","provider":"claude","run":"~/.tally/hooks/notify"}]}
```

```sh
ty hooks check
ty hooks test account.low
ty warning --threshold 10 --messages off
```

预览不会执行脚本。确认信任脚本后，添加 `--run` 才会实际测试。

### 所有接入方式

| 你想要 | 使用 | 从这里开始 |
|---|---|---|
| 在会话等待或额度偏低时运行自己的脚本 | `~/.tally/hooks.json` | [本地 Hook](docs/local-hooks.md) |
| 把签名事件推送到自己的 URL | `ty events sink set <url> --secret-stdin` | [等待事件](docs/session-wait-events.md) |
| 在脚本中读取额度和会话 | `ty status --json`、`ty ls --json`、`ty cost --json` | [状态字段](docs/status-state-observation.md) |
| 用自己的检查拦下启动 | `ty prespawn set '<command>'` | `ty help prespawn` |
| 准备每个新的 worktree | 你的 repo 中的 `.tally/worktree-setup.sh` | `ty help worktree` |
| 让你的智能体使用 Tally | `ty --skill`、`/tally` 命令和 MCP 工具 | [Harness 指南](docs/harness.md) |

### 只操作一个窗口

用 `ty ls` 查看地址。`ty msg t7 "Ready?" --dry-run` 预览消息，`ty restart t7` 请求重启该 Claude 窗口，`ty switch t7 work` 请求切换账号。请将 `t7` 和 `work` 换成你的地址和账号。`queued` 表示仍在排队。

## 安装

打开 DMG，将 **Tally.app** 拖进「应用程序」后启动。在「**设置 → 集成**」中选择要安装的 CLI 和代理工具。 [更多安装方式](#安装选项)

**Tally 的主命令是 `ty`**，名称可用时会同时创建兼容别名 `tally`。v0.85.151 之前的版本只附带 `tally`。

<a id="agent"></a>

### 把这段复制给 Claude Code 或 Codex

```text
请在这台 Mac 上安装 Tally 和代理集成。保留已有版本，不要覆盖其他 ty 或 tally。
如未安装，只从 https://github.com/jettoai/tally/releases/latest/download/Tally.dmg 下载。
用 macOS Gatekeeper 验证 App，核对开发者 Jetto AI, LLC（87Z993GX39）后安装到 /Applications。
验证失败、名称冲突或需要授权时停下来告诉我。
若有 /Applications/Tally.app/Contents/Helpers/ty，请用该完整路径依次执行
install --dry-run --json、install --json、doctor --json。若没有，报告版本并跳过代理集成。
分别报告 App、命令快捷方式和代理集成的结果。登录和 Hook 批准由我处理。
```

<a id="cli-setup"></a>

### 已安装新版 App，从终端设置

这一行会安装 CLI 快捷方式和 Claude Code、Codex 集成，无需打开设置页。请先确认 App 内置了 `ty`。

```sh
/Applications/Tally.app/Contents/Helpers/ty install
```

用相同路径执行 `doctor --json` 检查安装结果。快捷方式加入 PATH 后，运行 `ty --skill` 可查看代理操作指南。在 Codex 中用 `/hooks` 检查权限，再开启新会话。

## 看清 Token 花到哪里去了

Tally 在 Mac 上读取本地对话记录，按项目统计 Token 和按标价计算的费用。首次使用时，请先打开 App 生成报表。关闭 App 后，`ty cost --json` 会读取上次保存的报表。

<p align="center">
  <img src="assets/readme/tokens.png" width="452" alt="Tally · 看清 Token 花到哪里去了 · tokens">
</p>

<details>
<summary>花费页</summary>

花费页（分页默认打开的那页）把这些 Token 换算成金额：按 Anthropic 牌价计算每个项目的 Claude 用量，总额再拆成输入、缓存写入、缓存读取与输出。Codex 的 Token 会计入，但没有换算金额，因为 Tally 没有一份可信的 Codex 价目表。运行 `ty cost --json` 就能让脚本拿到同一份数字。

<p align="center">
  <img src="assets/readme/spend.png" width="452" alt="Tally · 看清 Token 花到哪里去了 · spend">
</p>

</details>

## 只读，只用于你自己付费的订阅

- 用量通过官方 `claude` 与 `codex` CLI 读取（`claude -p "/usage"` 与 `codex app-server`），所以没有 session key 或浏览器 cookie 需要交出去。
- Tally 从不代理、共享或转售访问权，也从不记录或发送任何 token。
- 单一原生 Swift app，没有 Electron；读取对话记录的核心用 Rust 编写。

<details>
<summary>工作原理（以及它绝不做的事）：每一次读取与少数几项具名写入</summary>

- **通过官方 CLI 获取用量。** 用量通过各家**官方 CLI** 读取（`claude -p "/usage"` 与
  `codex app-server`），由官方客户端向厂商验证身份并管理凭证。账号检测会检查登录属性。
- **只读，只有一个明确例外。** `claude auth login` 完成 OAuth 流程后就停手，所以 Tally
  帮你新建并登录的配置 home，第一次启动时仍会撞见首次运行向导：主题选择，以及要求你登录
  刚刚才登录的那个账号。所以在 Tally 自己驱动的一次登录之后（新增账号，或从卡片续签），
  它会把 Claude Code 自己记录「向导已完成」的那个字段 `hasCompletedOnboarding` 合并进
  那一个 home 的状态文件，Tally 新建的 home 也会预先带入你在既有账号上已经回答过的文件夹
  信任答案。只合并，绝不整份覆盖；解析不了的文件会直接拒写，而不是被改写；已经跑过向导
  的 home 会原封不动、逐字节保留。永不碰凭证，也永不扫描其他 home 去修补。
- **一个可选启用的 root 辅助程序，只做一件事。** 当 `fseventsd` 这类进程持续满载，Tally 会在
  `~/.tally/logs/process-forensics/` 留一份取证文件。要捕获 root 进程的 `sample` 与 `fs_usage` 需要
  root 权限，所以设置页（或 `ty forensics setup`）可以一次性安装一个辅助程序：由系统自己的密码
  窗口执行，Tally 看不到密码，只会写入两个 root 拥有的文件：
  `/Library/PrivilegedHelperTools/ai.jetto.tally.forensics` 与 `/etc/sudoers.d/tally-forensics`。
  辅助程序只接收一个进程编号，只运行那两个只读工具。你不设置就一直关闭，
  `ty forensics remove`（或设置页的「移除」按钮）会把两个文件都删掉。
- **永远只有一个轮询者。** 只有菜单栏应用会执行 CLI（默认每 1 分钟，可放宽到 2／5／15 分钟）。
  `ty` 启动器只读本机快照（`~/.tally/snapshot.json`，只有百分比和路径、绝无 token），
  开十个终端也不多读一次。
- **只碰你自己的账号。** 多账号指的是*你自己*付费、在*你自己*机器上的订阅。Tally 不代理、
  不共享、不转售访问权；切换账号只是用你本来就拥有的 config 目录启动官方 CLI。
- **本机为主，错误报告可选、默认关闭。** 除了用量读取本身、下面的匿名使用统计，以及你在设置里
  打开「发送崩溃与错误报告」后发送到 Sentry 的错误报告，没有任何东西离开你的机器。错误报告含
  错误堆栈、App 与 macOS 版本、Mac 机型、语言与时区，以及 Sentry 由连接推断的大致地区；
  绝不包含 IP、账号、用量数字或文件内容。在同一处可随时关闭。
- **匿名使用统计，默认开启。** Tally 启动时与运行期间约每天一次，把随机设备码、App 版本与版本类别
 发送到 jetto.ai，用于统计安装与使用人数。绝不发送你的账号、用量数字、项目名称
  或文件内容。和任何网络请求一样，服务器会看到你的 IP 地址与标准的 User-Agent 标头。在设置 > 关于
  关闭「发送匿名使用统计」，之后就不再发送任何东西。
- **面向集成的小型 API。** 仪表板与脚本通过 `ty` CLI 与 Tally 交互；没有 socket 或服务器可连。
  - `ty status --json` 是读取端：每个账号剩余的额度窗与重置时间，外加 `sessions`，
    每个受监督的会话一条，带有它的 `pid`、`project`、`state`、`model`、`effort` 与
    `taskList`（它写入的任务列表）。报告带有 `"version": 1`，并且只增不改：之后的版本可能新增
    字段，既有字段永不消失或改变含义。
  - 先用 `ty ls` 查地址。`ty msg t7 "好了吗？"` 使用原生消息通道。只有需要在终端输入并按下 Return 时，才用 `ty submit t7 "好了吗？"`。

</details>

### 日常 CLI 快速开始

从这一版起，首次登录时会预先勾选“设置 AI 助手集成”。点击“完成并设置”会安装助手指南、收件提醒与 Codex 北极星 Hook，也可以取消勾选，稍后前往“设置 → 集成”启用。请在 Codex 的 `/hooks` 检查权限，再打开新对话。

可用 `ty install`、`ty doctor`、`ty repair`、`ty uninstall` 管理同一套集成。还没有快捷方式时可运行 `/Applications/Tally.app/Contents/Helpers/ty install`，添加 `--dry-run` 可先检查。卸载会保留单独调整的项目规则、账号和独立安装的工具。要一并移除应用，请用“设置 → 关于 → 卸载 Tally”。直接移到废纸篓会跳过清理。

要一并移除 Tally 添加到个人和项目规则的内容，请用 `ty uninstall --all`。应用的卸载流程也包含此步骤，无法核实安装记录时会停止。

App 不修改 PATH，也不覆盖 Astral 的 `ty`。若 PATH 未选中 Tally 快捷方式，确认链接指向已安装的 Tally app 后可使用 `~/.local/bin/ty`。现有 `tally` 后端命令仍可使用。可选源码脚本 `scripts/install-ty.sh` 需要 Cargo 和已安装的后端，自行管理快捷方式及 `tally` 兼容别名；app 不接管这种旧安装。

- `ty claude` 和 `ty cc` 启动 Claude，`ty codex` 和 `ty cx` 启动 Codex。
- `ty ls` 列出会话，`ty read t7` 读取会话。
- `ty msg t7 'text' --dry-run` 预览原生消息。`ty message app/codex 'text'` 在账号和 thread 可验证时使用 Codex 原生队列，Claude 目标使用原生 socket。没有原生地址就停止，不会自动退回打字。发送不代表收到。
- `ty submit t7 'text'` 输入并按 Return。默认拒绝对话框。`--dry-run` 预览，`--json` 输出 JSON。`--if idle` 不可与 `--wait` 或 `--async` 合用；等待可用 `--timeout SECONDS`。`ty submit t7 'text' --async` 返回 requestId，`ty wait <request-id> [--timeout SECONDS] [--json]` 只报告该请求证据；原生消息没有收件证据仍为 unconfirmed。斜线命令仅限 Claude，`/clear` 请用 `ty clear`。
- `ty clear t7 --dry-run` 预览智能清除。窗口忙碌、有子代理运行或状态不明时会拒绝清除。执行前须确认可能切换账号或 provider，脚本可用 `--yes`。若预览显示 `receiverReady: false`，须先升级 supervisor。既有 session clear 保留，`ty send` 和 `ty type` 仍兼容。
- `ty --help` 显示日常命令，`ty help <command>` 显示单个命令的完整说明，`ty help --all` 列出后端命令。Zsh 加载 `compinit` 后运行 `source <(ty completion zsh)`，可补全命令和会话地址。

## 功能

每项功能的一行索引；完整说明在 [docs/features.zh-CN.md](docs/features.zh-CN.md)。

| 在哪里 | 你会得到什么 |
|---|---|
| [仪表盘](docs/features.zh-CN.md#仪表盘) | 账号池与预测、用量顾问、菜单栏条、可钉住的毛玻璃面板、卡片与列表密度、按项目的 Token 用量、重置时间、登录状态、Codex 额度重置存量 |
| [会话看板](docs/features.zh-CN.md#会话看板) | 每段对话一张卡片、卡住状态、红点、每个会话的 CPU 与内存 |
| [启动控制平面](docs/features.zh-CN.md#启动控制平面) | 智选、撞上限接管、`/clear` 时搬家、提前开窗、`ty type`、worktree、重载，以及 `ty` CLI（含 `ty status --json`）、status line、Claude Code skill、shell shim 与 harness 工具 |
| [外观与细节](docs/features.zh-CN.md#外观与细节) | 六种 app 语言、原生 Swift、只有一个第三方依赖 |

## 常见问题

<details>
<summary>怎么在 macOS 菜单栏同时看多个 Claude Max 账号的额度？</summary>

让每个账号各自登录 Claude Code，各用自己的配置目录（例如
`CLAUDE_CONFIG_DIR=~/.claude2 claude`，再登录）。Tally 会找出每一个 `~/.claude*` 登录与每一个
Codex 安装，每个账号各占一行显示 5 小时、每周与旗舰模型窗口，并把同一家的账号合成一个余量池
显示在菜单栏。

</details>

<details>
<summary>Tally 是 proxy 或账号共享工具吗？</summary>

不是。Tally 不介入 Claude Code 与 Anthropic 之间，也不代理、不共享、不转售任何访问权限。它通过官方
CLI 读取每个账号的用量，`ty claude` 则用余量最多那个账号的配置目录启动官方 CLI。每个账号
都是你自己付费订阅、跑在你自己的 Mac 上。

</details>

<details>
<summary>Tally 和 ccusage 或其他用量工具有什么不同？</summary>

[ccusage](https://github.com/ryoppippi/ccusage) 这类工具是终端 CLI，从本地 log 估算 token
花费。Tally 是原生菜单栏 app，显示厂商实际强制的额度窗口（5 小时、每周、旗舰模型），
一次覆盖每个 Claude 与 Codex 账号，还附带一个依据这些数字行动的启动器。Token 视图也把「我到底烧了多少、烧在哪」这题一并覆盖，按项目拆分，直接读
本地 transcript，不做金额猜测。而会话看板又比 ccusage 与其他用量仪表都再深一层：每一段运行中的会话都是一张
卡片，谁卡住在等你、每一段又占了机器多少资源，细到是哪个进程占着内存。只读，仅用于你自己
付费的订阅。

</details>

<details>
<summary>Tally 和 CodexBar、Claude Usage Tracker、Usage4Claude 有什么不同？</summary>

截至 2026 年 10 月，它们都是原生菜单栏仪表，其中几个现在也能显示多个账号。Tally 多做的是：
只通过官方 `claude` 与 `codex` CLI 读取用量，所以不需要提供 session key 或浏览器 cookie；
把每一家的账号合成一个余量池，并预测按你当前的速度何时用完；`ty claude` 依剩余额度与重置
时间为每个新会话选账号，某个账号撞到上限时，在下一个账号上续跑同一段对话。CodexBar 覆盖
更多服务（Cursor、Copilot、Gemini 等），如果你是用同一个账号跨多个 AI 工具，它可能更适合你。

</details>

<details>
<summary>Tally 如何访问 Keychain？</summary>

用量通过官方 CLI 获取，账号检测只检查属性。Claude 登录期限的读取程序也会读取凭证文件，
但如果预先检查发现 Keychain 已锁定，或无法确认读取程序受信任，就会跳过访问，期限保持未知。
检查与读取之间 Keychain 状态仍可能改变，因此仍有可能出现授权窗口。
登录仍交由官方 CLI 执行，Tally 的登录流程不会直接修改凭证。

</details>

<details>
<summary>所有账号都满了会怎样？</summary>

不会有戏剧性后果：仪表如实显示，`ty claude` 警告后直接裸启动官方 CLI，
自动接管则原地不动、不会空转循环。

</details>

<details>
<summary>自动接管会弄丢我的对话吗？</summary>

不会：它在下一个账号上续跑同一份会话记录（只新增、原始记录永不被修改）。
被中断的工具调用可能会在切换后重跑一次。

</details>

<details>
<summary>status line 集成会破坏我自定义的 status line 吗？</summary>

不会。你自己的命令会照原样继续运行，喂进同一份 session JSON；Tally 只是在后面加一段
信号，如果你已经显示账号名称就会跳过那部分，移除时逐字节还原成原本的注册，就算
tally 这个二进制哪天消失了，也会直接回退到运行你原本的命令。

</details>

## 要求

- macOS 14+
- [Claude Code](https://claude.com/claude-code) 与／或 Codex CLI（`~/.codex`）。如果这台 Mac
  两个都还没有，第一次打开 Tally 时出现的窗口会帮你安装其中一个，并带你完成登录。
- 第二个 Claude 账号：**设置 → 账号 → 添加账号**。（进阶：它其实就是多一个 config 目录，
  所以用 `CLAUDE_CONFIG_DIR=~/.claude2 claude` 再登录也可以。）

## 安装选项

从 [Releases](https://github.com/jettoai/tally/releases/latest) 下载最新的公证 DMG，
把 **Tally.app** 拖进「应用程序」后启动即可，之后的更新会在应用内自动送达。

<details>
<summary>或从源码构建</summary>

```sh
brew install xcodegen   # 一次性
git clone https://github.com/jettoai/tally && cd tally
xcodegen generate
xcodebuild build -project Tally.xcodeproj -scheme Tally -configuration Release -destination 'platform=macOS'
xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Release -destination 'platform=macOS'
```

</details>

**设置 → 集成** 里每一项都是一键安装、一键干净移除，
上方还有一个「全部安装」开关管住整组：CLI 工具、shell shim（让裸的 `claude` / `codex`
也遵循你的策略）、status line 信号、会话看板的通知 hook、subagent 计数 hook、额度警示
hook，以及带着 `/tally` 命令的 Claude Code skill。每一行 hook 都给同一个承诺：你原本注册在那个事件上的东西照常运行，
移除时也只拿掉 Tally 自己那一条。把既有账号接上共享配置在这里也有一行，但刻意不纳入
「全部安装」：那一项会在 config home 之间搬动对话，而一个意思是「全部打开」的按键，
未必也代表那件事。

shim 和 `ty claude` 的区别：装了设置页的 shim，而且 Claude 那一行的“启动账号”没有选“关闭”，直接输入 `claude` 也会先帮你挑账号。`ty claude`（也就是下面的 `c` 和 `cc`）多做两件 shim 做不到的事：撞到用量上限时，对话自动接到别的账号继续，暂时没有别的账号有额度就停在原处、每 15 秒重试一次；`--continue` 按对话 id 接回 Tally 在这个目录最后看着的那段对话，也就是最近一次用 `ty claude` 跑的那段；这个目录没有这条记录、或那段对话已经不在时，才改为接回目录里最新的一段，不管它是怎么开的。

可选的 shell 快捷方式：

```sh
alias c='ty claude'
alias cc='ty claude --continue'
```

## 本地化

Tally 内置 English、繁體中文、简体中文、日本語、한국어与 Türkçe，设置页实时切换、免重启。
所有字符串集中在单一 Xcode String Catalog
（[`Tally/Resources/Localizable.xcstrings`](Tally/Resources/Localizable.xcstrings)），
新增语言就是「多填一列」的单文件 PR。标准是「读起来像操作系统原生文案、不像翻译」；
修正既有语言与新增语言一样欢迎。

## 参与贡献

欢迎 issue 与 pull request。开发环境照上方「从源码构建」，另有两条让项目保持健康的惯例：

- `project.yml` 是唯一事实来源；`Tally.xcodeproj` 由 XcodeGen 生成、永不手改。
- 新增用户可见字符串一律走 `L("…")` helper 进 String Catalog，六种语言一次填齐。

每个 PR 保持单一意图，并把「为什么」写进描述。

## 致谢

Tally 走在几个优秀项目开出的路上：

- [ccusage](https://github.com/ryoppippi/ccusage)：最早把 Claude Code 本地日志变成用量洞察，
  证明了开发者有多想看到自己的数字。
- [OpenUsage](https://github.com/robinebers/openusage) 与
  [AIUsage](https://github.com/sylearn/AIUsage)：确立了菜单栏仪表一眼看用量的形式；
  Tally 的存在，是因为我们想把这一眼同时看遍多个账号。
- [Sparkle](https://sparkle-project.org)：驱动应用内自动更新。

## 许可证

[MIT](LICENSE) © [jetto](https://jetto.ai)

<p align="center"><sub>免费开源 · 由 <a href="https://jetto.ai">Jetto</a> 打造 · 一款 macOS 菜单栏 AI 用量监控工具，盯住 Claude 与 Codex 的额度限制</sub></p>
