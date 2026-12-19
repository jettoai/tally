<p align="right"><a href="README.md">English</a> · <b>繁體中文</b> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.ja.md">日本語</a> · <a href="README.ko.md">한국어</a></p>

<p align="center"><img src="assets/cover.png" width="100%" alt="Tally 從螢幕右側展開，九個示範工作階段中有一個待回覆。"></p>

<p align="center">哪個專案在等你回覆、Claude 和 Codex 還剩多少額度，滑到螢幕邊緣就能看見。</p>

<p align="center">
  <a href="https://github.com/jettoai/tally/releases/latest/download/Tally.dmg"><img src="assets/download-macos-zh-TW.svg" alt="下載 macOS 版" width="218"></a>
  <br><sub>免費 · macOS 14 以上 · <a href="#安裝">安裝說明</a> · <a href="#headless">Rust CLI</a> · <a href="#agent">請 Agent 安裝</a> · <a href="https://github.com/jettoai/tally/releases">版本說明</a></sub>
</p>

## 一個專案一列，待回覆排最前面

瀏海拖到螢幕上、下緣會變成橫排，貼到左、右側則變成直排。滑到用量環就能查看各帳號餘額，滑到終端機圖示就能並排看 Claude 和 Codex 的狀態。點一下工作階段就能回到對話。

<p align="center">
  <img src="assets/readme/accounts.png" width="960" alt="四種停靠位置的示範畫面。左上從頂端往下展開，右上從底部往上展開，下排分別從左右兩側展開。">
</p>

<details>
<summary>查看完整用量面板（示範資料）</summary>

<p align="center">
  <img src="assets/readme/usage.png" width="452" alt="查看完整用量面板（示範資料）">
</p>

</details>

## 帳號可以手動選，也可以交給智選

手動模式讓你指定帳號。智選會在啟動時，依剩餘額度和重置時間挑選帳號。Tally 透過官方 CLI 唯讀查詢你自己的付費訂閱用量。

```sh
ty claude
ty codex
```

<a id="headless"></a>

## 不用開 App，也能用 Rust CLI

在 Mac 裝好 [Tally](#cli-setup) 後，即使選單列 App 沒有執行，也能在終端機列出受管工作階段、檢查 Agent 整合、驗證本機 Hook 設定。

```sh
ty ls --json
ty doctor --json
ty hooks check
```

寫腳本時可直接讀取 `ty ls --json` 回傳的 `windows` 陣列。要讓 Claude Code 或 Codex 知道怎麼操作，執行 `ty --skill` 就能取得指令指南。

目前 Rust CLI 隨 macOS 版 Tally.app 提供。需要最新額度或智選帳號時，請讓 App 在背景執行。

## 打造自己的工作流程

13 個工作階段共用一個 Claude 帳號。當額度剩 10%，讓自己的腳本提醒一次，所有對話都保持安靜。

建立自己的腳本後，用以下內容建立 `~/.tally/hooks.json`；若檔案已存在，就把這個物件加入它的 `hooks` 陣列。 [設定教學與可執行範例](docs/local-hooks.md)

```json
{"hooks":[{"on":"account.low","provider":"claude","run":"~/.tally/hooks/notify"}]}
```

```sh
ty hooks check
ty hooks test account.low
ty warning --threshold 10 --messages off
```

預覽不會執行腳本。確認信任腳本後，加上 `--run` 才會實際測試。

### 所有接入方式

| 你想要 | 使用 | 從這裡開始 |
|---|---|---|
| 在工作階段等待或額度偏低時執行自己的腳本 | `~/.tally/hooks.json` | [本機 Hook](docs/local-hooks.md) |
| 把簽章事件推送到自己的 URL | `ty events sink set <url> --secret-stdin` | [等待事件](docs/session-wait-events.md) |
| 在腳本中讀取額度和工作階段 | `ty status --json`、`ty ls --json`、`ty cost --json` | [狀態欄位](docs/status-state-observation.md) |
| 用自己的檢查擋下啟動 | `ty prespawn set '<command>'` | `ty help prespawn` |
| 準備每個新的 worktree | 你的 repo 中的 `.tally/worktree-setup.sh` | `ty help worktree` |
| 讓你的代理使用 Tally | `ty --skill`、`/tally` 指令和 MCP 工具 | [Harness 指南](docs/harness.md) |

### 只操作一個視窗

用 `ty ls` 查看地址。`ty msg t7 "Ready?" --dry-run` 預覽傳訊，`ty restart t7` 要求重啟該 Claude 視窗，`ty switch t7 work` 要求切換帳號。請將 `t7` 與 `work` 換成你的地址和帳號。收到 `queued` 代表仍在排隊。

## 安裝

打開 DMG，將 **Tally.app** 拖進「應用程式」後啟動。在「**設定 → 整合**」選擇要安裝的 CLI 和代理工具。 [更多安裝方式](#安裝選項)

**Tally 的主指令是 `ty`**，名稱可用時會一併建立相容別名 `tally`。v0.85.151 以前的版本只附 `tally`。

<a id="agent"></a>

### 複製這段給 Claude Code 或 Codex

```text
請在這台 Mac 安裝 Tally 和代理整合。保留既有版本，不要覆蓋其他 ty 或 tally。
若尚未安裝，只從 https://github.com/jettoai/tally/releases/latest/download/Tally.dmg 下載。
用 macOS Gatekeeper 驗證 App，核對開發者 Jetto AI, LLC（87Z993GX39）後裝到 /Applications。
驗證失敗、名稱衝突或需要授權時停下來告訴我。
若有 /Applications/Tally.app/Contents/Helpers/ty，請用該完整路徑依序執行
install --dry-run --json、install --json、doctor --json。若沒有，回報版本，跳過代理整合。
分開回報 App、指令捷徑和代理整合的結果。登入和 Hook 核准由我處理。
```

<a id="cli-setup"></a>

### 已裝新版 App，從終端機設定

這一行會安裝 CLI 捷徑和 Claude Code、Codex 整合，不用開設定頁。請先確認 App 內附 `ty`。

```sh
/Applications/Tally.app/Contents/Helpers/ty install
```

用同一路徑執行 `doctor --json` 檢查安裝結果。捷徑加入 PATH 後，執行 `ty --skill` 可讀取代理操作指南。請在 Codex 用 `/hooks` 檢查權限，再開啟新對話。

## 看清 Token 花到哪裡

Tally 在 Mac 上讀取本機對話紀錄，依專案統計 Token 和牌價費用。第一次請先開啟 App 產生報表。關閉 App 後，`ty cost --json` 會讀取上次儲存的報表。

<p align="center">
  <img src="assets/readme/tokens.png" width="452" alt="Tally · 看清 Token 花到哪裡 · tokens">
</p>

<details>
<summary>花費頁</summary>

花費頁（分頁預設打開的那頁）把這些 Token 換算成金額：依 Anthropic 牌價計算每個專案的 Claude 用量，總額再拆成輸入、快取寫入、快取讀取與輸出。Codex 的 Token 會計入，但沒有換算金額，因為 Tally 沒有一份可信的 Codex 價目表。跑 `ty cost --json` 就能讓腳本拿到同一份數字。

<p align="center">
  <img src="assets/readme/spend.png" width="452" alt="Tally · 看清 Token 花到哪裡 · spend">
</p>

</details>

## 唯讀，只用你自己付費的訂閱

- 用量透過官方 `claude` 與 `codex` CLI 讀取（`claude -p "/usage"` 與 `codex app-server`），所以沒有 session key 或瀏覽器 cookie 需要交出去。
- Tally 從不代理、共享或轉售存取權，也從不記錄或傳送任何 token。
- 一個原生 Swift app、沒有 Electron；讀對話紀錄的核心用 Rust 寫。

<details>
<summary>運作方式（以及它絕不做的事）：每一次讀取與少數幾項具名寫入</summary>

- **透過官方 CLI 取得用量。** 用量透過各家**官方 CLI** 讀取（`claude -p "/usage"` 與
  `codex app-server`），由官方客戶端向原廠驗證身分並管理憑證。帳號偵測會檢查登入屬性。
- **唯讀，只有一個明確例外。** `claude auth login` 完成 OAuth 流程後就停手，所以 Tally
  幫你新建並登入的設定 home，第一次啟動時仍會撞見首次執行精靈：主題選擇，以及要求你登入
  剛剛才登入的那個帳號。所以在 Tally 自己驅動的一次登入之後（新增帳號，或從卡片續簽），
  它會把 Claude Code 自己記錄「精靈已完成」的那個欄位 `hasCompletedOnboarding` 合併進
  那一個 home 的狀態檔，Tally 新建的 home 也會預先帶入你在既有帳號上已經回答過的資料夾
  信任答案。只合併，絕不整份覆寫；解析不了的檔案會直接拒寫，而不是被改寫；已經跑過精靈
  的 home 會原封不動、逐位元組保留。永不碰憑證，也永不掃描其他 home 去修補。
- **一個選擇性啟用的 root 輔助程式，只做一件事。** 當 `fseventsd` 這類行程持續滿載，Tally 會在
  `~/.tally/logs/process-forensics/` 留一份取證檔。要擷取 root 行程的 `sample` 與 `fs_usage` 需要
  root 權限，所以設定頁（或 `ty forensics setup`）可以一次性安裝一個輔助程式：由系統自己的密碼
  視窗執行，Tally 看不到密碼，只會寫入兩個 root 擁有的檔案：
  `/Library/PrivilegedHelperTools/ai.jetto.tally.forensics` 與 `/etc/sudoers.d/tally-forensics`。
  輔助程式只接收一個行程編號，只執行那兩個唯讀工具。你不設定就一直關閉，
  `ty forensics remove`（或設定頁的「移除」按鈕）會把兩個檔案都拿掉。
- **永遠只有一個輪詢者。** 只有選單列 app 會執行 CLI（預設每 1 分鐘，可放寬到 2／5／15 分鐘）。
  `ty` 啟動器只讀本機快照（`~/.tally/snapshot.json`，只有百分比和路徑、絕無 token），
  開十個終端也不多讀一次。
- **只碰你自己的帳號。** 多帳號指的是*你自己*付費、在*你自己*機器上的訂閱。Tally 不代理、
  不共享、不轉售存取權；切換帳號只是用你本來就擁有的 config 目錄啟動官方 CLI。
- **本機為主，錯誤回報可選、預設關閉。** 除了用量讀取本身、下面的匿名使用統計，以及你在設定裡
  打開「傳送當機與錯誤回報」後送到 Sentry 的錯誤回報，沒有任何東西離開你的機器。錯誤回報含
  錯誤堆疊、App 與 macOS 版本、Mac 機型、語系與時區，以及 Sentry 由連線推得的大致地區；
  絕不含 IP、帳號、用量數字或檔案內容。在同一處可隨時關閉。
- **匿名使用統計，預設開啟。** Tally 啟動時與執行期間約每天一次，把隨機裝置碼、App 版本與版本別
 送到 jetto.ai，用來計算安裝與使用人數。絕不送你的帳號、用量數字、專案名稱
  或檔案內容。和任何網路請求一樣，伺服器會看到你的 IP 位址與標準的 User-Agent 標頭。在設定 > 關於
  關閉「傳送匿名使用統計」，之後就不再傳送任何東西。
- **給整合用的小型 API。** 儀表板與腳本透過 `ty` CLI 與 Tally 溝通；沒有 socket 或伺服器可連。
  - `ty status --json` 是讀取端：每個帳號剩餘的額度窗與重置時間，外加 `sessions`，
    每個受監督的 session 一筆，帶有它的 `pid`、`project`、`state`、`model`、`effort` 與
    `taskList`（它寫入的任務清單）。報告帶有 `"version": 1`，而且只加不改：之後版本可能新增
    欄位，既有欄位永不消失或改變意義。
  - 先用 `ty ls` 查地址。`ty msg t7 "好了嗎？"` 走原生通訊。只有需要在終端機輸入並按下 Return 時，才用 `ty submit t7 "好了嗎？"`。

</details>

### 日常 CLI 快速開始

從這一版起，首次登入時會預先勾選「設定 AI 助理整合」。按「完成並設定」會安裝助理指南、收件提醒與 Codex 北極星 Hook，也可取消勾選，稍後到「設定 → 整合」啟用。請在 Codex 的 `/hooks` 檢查權限，再開啟新對話。

同一套整合可用 `ty install`、`ty doctor`、`ty repair`、`ty uninstall` 管理。還沒有捷徑時可執行 `/Applications/Tally.app/Contents/Helpers/ty install`，加上 `--dry-run` 可先檢查。解除安裝會保留另行調整的專案規則、帳號與獨立安裝的工具。要連 App 一起移除，請用「設定 → 關於 → 解除安裝 Tally」。直接丟進垃圾桶會略過清理。

要一併移除 Tally 加入個人與專案規則的內容，請用 `ty uninstall --all`。App 的解除安裝也包含這一步，無法核對安裝紀錄時會停止。

App 不會修改 PATH 或覆蓋 Astral 的 `ty`。若 PATH 未選到 Tally 捷徑，確認連結指向已安裝的 Tally app 後可使用 `~/.local/bin/ty`。既有 `tally` 後端指令仍可使用。選用的原始碼腳本 `scripts/install-ty.sh` 需要 Cargo 與已安裝的後端，並自行管理捷徑及 `tally` 相容別名；app 不接管這種既有安裝。

- `ty claude` 和 `ty cc` 啟動 Claude，`ty codex` 和 `ty cx` 啟動 Codex。
- `ty ls` 列出 session，`ty read t7` 讀取 session。
- `ty msg t7 'text' --dry-run` 預覽原生訊息。`ty message app/codex 'text'` 在帳號與 thread 可驗證時使用 Codex 原生佇列，Claude 目標使用原生 socket。沒有原生地址就停止，不會自動退回打字。送出不代表收到。
- `ty submit t7 'text'` 輸入並按 Return。預設拒絕對話框。`--dry-run` 預覽，`--json` 輸出 JSON。`--if idle` 不可與 `--wait` 或 `--async` 併用；等待可用 `--timeout SECONDS`。`ty submit t7 'text' --async` 回傳 requestId，`ty wait <request-id> [--timeout SECONDS] [--json]` 只回報該請求證據；原生訊息沒有收件證據仍為 unconfirmed。斜線指令僅限 Claude，`/clear` 請用 `ty clear`。
- `ty clear t7 --dry-run` 預覽智慧清除。視窗忙碌、有子代理執行或狀態不明時會拒絕清除。執行前須確認可能切換帳號或 provider，腳本可用 `--yes`。若預覽顯示 `receiverReady: false`，須先升級 supervisor。既有 session clear 保留，`ty send` 和 `ty type` 仍相容。
- `ty --help` 顯示日常指令，`ty help <command>` 顯示單一指令的完整說明，`ty help --all` 列出後端指令。Zsh 載入 `compinit` 後執行 `source <(ty completion zsh)`，可補全指令與 session 地址。

## 功能

每項功能的一行索引；完整說明在 [docs/features.zh-TW.md](docs/features.zh-TW.md)。

| 在哪裡 | 你會得到什麼 |
|---|---|
| [儀表板](docs/features.zh-TW.md#儀表板) | 帳號池與預測、用量顧問、選單列 strip、可釘選的毛玻璃面板、卡片與清單密度、依專案的 Token 用量、重置時間、登入狀態、Codex 額度重置存量 |
| [session 看板](docs/features.zh-TW.md#session-看板) | 每段對話一張卡片、卡住狀態、紅點、每個 session 的 CPU 與記憶體 |
| [啟動控制平面](docs/features.zh-TW.md#啟動控制平面) | 智選、撞上限接手、`/clear` 時搬家、提早開窗、`ty type`、worktree、重載，以及 `ty` CLI（含 `ty status --json`）、status line、Claude Code skill、shell shim 與 harness 工具 |
| [介面與細節](docs/features.zh-TW.md#介面與細節) | 六種 app 語言、原生 Swift、只有一個第三方依賴 |

## 常見問題

<details>
<summary>怎麼在 macOS 選單列同時看多個 Claude Max 帳號的額度？</summary>

讓每個帳號各自登入 Claude Code，各用自己的設定資料夾（例如
`CLAUDE_CONFIG_DIR=~/.claude2 claude`，再登入）。Tally 會找出每一個 `~/.claude*` 登入與每一個
Codex 安裝，每個帳號各佔一列顯示 5 小時、每週與旗艦模型視窗，並把同一家的帳號合成一個餘量池
顯示在選單列。

</details>

<details>
<summary>Tally 是 proxy 或帳號共享工具嗎？</summary>

不是。Tally 不介在 Claude Code 與 Anthropic 之間，也不代理、不共享、不轉賣任何存取。它透過官方
CLI 讀取每個帳號的用量，`ty claude` 則用餘量最多那個帳號的設定資料夾啟動官方 CLI。每個帳號
都是你自己付費訂閱、跑在你自己的 Mac 上。

</details>

<details>
<summary>Tally 跟 ccusage 或其他用量工具有什麼不同？</summary>

[ccusage](https://github.com/ryoppippi/ccusage) 這類工具是終端機 CLI，從本機 log 估算 token
花費。Tally 是原生選單列 app，顯示廠商實際強制的額度視窗（5 小時、每週、旗艦模型），一次涵蓋
每個 Claude 與 Codex 帳號，還附一個依這些數字行動的啟動器。Token 視圖也把「我到底燒了多少、
燒在哪」這題一併涵蓋，依專案拆分，直接讀本機 transcript，不做金額猜測。而 session 看板又比
ccusage 與其他用量儀表再深一層：每一段執行中的 session 都是
一張卡片，誰卡住在等你、每一段又佔了機器多少資源，細到是哪個行程佔著記憶體。唯讀，
只用於你自己付費的訂閱。

</details>

<details>
<summary>Tally 跟 CodexBar、Claude Usage Tracker、Usage4Claude 有什麼不同？</summary>

截至 2026 年 10 月，它們都是原生選單列儀表，其中幾個現在也能顯示多個帳號。Tally 多做的是：
只透過官方 `claude` 與 `codex` CLI 讀取用量，所以不需要提供 session key 或瀏覽器 cookie；
把每一家的帳號合成一個餘量池，並預測以你目前的速度何時用完；`ty claude` 依剩餘額度與重置
時間替每個新 session 選帳號，某個帳號撞到上限時，在下一個帳號接續同一段對話。CodexBar 涵蓋
更多服務（Cursor、Copilot、Gemini 等），如果你是用同一個帳號跨多個 AI 工具，它可能更適合你。

</details>

<details>
<summary>Tally 如何存取 Keychain？</summary>

用量透過官方 CLI 取得，帳號偵測只檢查屬性。Claude 登入期限的讀取程序也會讀取憑證文件，
但若事前檢查發現 Keychain 已鎖定，或無法確認讀取程序受到信任，就會略過存取，期限維持未知。
檢查與讀取之間 Keychain 狀態仍可能改變，因此仍有可能出現授權視窗。
登入仍交由官方 CLI 執行，Tally 的登入流程不會直接修改憑證。

</details>

<details>
<summary>所有帳號都滿了會怎樣？</summary>

不會有戲劇性後果：儀表照實顯示，`ty claude` 警告後直接裸啟動官方 CLI，
自動接手則原地不動、不會空轉迴圈。

</details>

<details>
<summary>自動接手會弄丟我的對話嗎？</summary>

不會：它在下一個帳號上續跑同一份 session 紀錄（只新增、原始紀錄永不被修改）。
被中斷的工具呼叫可能會在切換後重跑一次。

</details>

<details>
<summary>status line 整合會弄壞我自訂的 status line 嗎？</summary>

不會。你自己的指令會照原樣繼續執行，餵進同一份 session JSON；Tally 只是在後面加一段
訊號，如果你已經顯示帳號名稱就會跳過那部分，移除時逐位元組還原成原本的註冊，就算
tally 這個 binary 哪天不見了，也會直接 fallback 回執行你原本的指令。

</details>

## 需求

- macOS 14+
- [Claude Code](https://claude.com/claude-code) 與／或 Codex CLI（`~/.codex`）。如果這台 Mac
  兩個都還沒有，第一次打開 Tally 時出現的視窗會幫你安裝其中一個，並帶你完成登入。
- 第二個 Claude 帳號：**設定 → 帳號 → 新增帳號**。（進階：它其實就是多一個 config 目錄，
  所以用 `CLAUDE_CONFIG_DIR=~/.claude2 claude` 再登入也可以。）

## 安裝選項

從 [Releases](https://github.com/jettoai/tally/releases/latest) 下載最新的公證 DMG，
把 **Tally.app** 拖進「應用程式」後啟動即可，之後的更新會在 app 內自動送達。

<details>
<summary>或從原始碼建置</summary>

```sh
brew install xcodegen   # 一次性
git clone https://github.com/jettoai/tally && cd tally
xcodegen generate
xcodebuild build -project Tally.xcodeproj -scheme Tally -configuration Release -destination 'platform=macOS'
xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Release -destination 'platform=macOS'
```

</details>

**設定 → 整合** 裡每一項都是一鍵安裝、一鍵乾淨移除，
上方還有一個「全部安裝」開關管住整組：CLI 工具、shell shim（讓裸的 `claude` / `codex`
也遵循你的策略）、status line 訊號、session 看板的通知 hook、subagent 計數 hook、額度警示
hook，以及帶著 `/tally` 指令的 Claude Code skill。每一列 hook 都給同一個承諾：你原本註冊在那個事件上的東西照常執行，
移除時也只拿掉 Tally 自己那一筆。把既有帳號接上共用設定在這裡也有一列，但刻意不納入
「全部安裝」：那一項會在 config home 之間搬動對話，而一個意思是「全部打開」的按鍵，
未必也代表那件事。

shim 和 `ty claude` 的差別：裝了設定頁的 shim，而且 Claude 那列的「啟動帳號」沒有選「關閉」，直接打 `claude` 也會先幫你挑帳號。`ty claude`（也就是下面的 `c` 和 `cc`）多做兩件 shim 做不到的事：撞到用量上限時，對話自動接到別的帳號繼續，暫時沒有別的帳號有額度就停在原處、每 15 秒重試一次；`--continue` 照對話 id 接回 Tally 在這個目錄最後看著的那段對話，也就是最近一次用 `ty claude` 跑的那段；這個目錄沒有這筆紀錄、或那段對話已經不在時，才改接回目錄裡最新的一段，不管它是怎麼開的。

可選的 shell 捷徑：

```sh
alias c='ty claude'
alias cc='ty claude --continue'
```

## 在地化

Tally 內建 English、繁體中文、简体中文、日本語、한국어與 Türkçe，設定頁即時切換、免重啟。
所有字串集中在單一 Xcode String Catalog
（[`Tally/Resources/Localizable.xcstrings`](Tally/Resources/Localizable.xcstrings)），
新增語言就是「多填一欄」的單檔 PR。標準是「讀起來像作業系統原生文案、不像翻譯」；
修正既有語言與新增語言一樣歡迎。

## 參與貢獻

歡迎 issue 與 pull request。開發環境照上方「從原始碼建置」，另有兩條讓專案保持健康的慣例：

- `project.yml` 是唯一真相來源；`Tally.xcodeproj` 由 XcodeGen 產生、永不手改。
- 新增使用者可見字串一律走 `L("…")` helper 進 String Catalog，六種語言一次填齊。

每個 PR 保持單一意圖，並把「為什麼」寫進描述。

## 致謝

Tally 走在幾個優秀專案開出的路上：

- [ccusage](https://github.com/ryoppippi/ccusage)：最早把 Claude Code 本機日誌變成用量洞察，
  證明了開發者有多想看到自己的數字。
- [OpenUsage](https://github.com/robinebers/openusage) 與
  [AIUsage](https://github.com/sylearn/AIUsage)：確立了選單列儀表一眼看用量的形式；
  Tally 的存在，是因為我們想把這一眼同時看遍多個帳號。
- [Sparkle](https://sparkle-project.org)：驅動 app 內自動更新。

## 授權

[MIT](LICENSE) © [jetto](https://jetto.ai)

<p align="center"><sub>免費開源 · by <a href="https://jetto.ai">Jetto</a> · Claude 與 Codex 額度的 macOS 選單列 AI 用量監控工具</sub></p>
