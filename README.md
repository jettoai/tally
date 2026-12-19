<p align="right"><b>English</b> · <a href="README.zh-TW.md">繁體中文</a> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.ja.md">日本語</a> · <a href="README.ko.md">한국어</a></p>

<p align="center"><img src="assets/cover.png" width="100%" alt="Tally at the right edge of the screen. One of nine demo sessions is awaiting a reply."></p>

<p align="center">See which projects need a reply, check Claude and Codex quotas and choose an account without leaving your editor.</p>

<p align="center">
  <a href="https://github.com/jettoai/tally/releases/latest/download/Tally.dmg"><img src="assets/download-macos.svg" alt="Download for macOS" width="254"></a>
  <br><sub>Free · macOS 14 or later · <a href="#install">Install guide</a> · <a href="#headless">Rust CLI</a> · <a href="#agent">Install with an agent</a> · <a href="https://github.com/jettoai/tally/releases">Release notes</a></sub>
</p>

## One project per row

Drag the strip to any screen edge. It turns horizontal at the top or bottom and vertical on either side. Hover over the terminal icon to see Claude and Codex side by side, with projects waiting for you at the top. Click a session to return to it.

<p align="center">
  <img src="assets/readme/accounts.png" width="960" alt="Four placements with demo data. Top left expands downward, top right expands upward. The lower pair opens inward from the left and right edges.">
</p>

<details>
<summary>View the full usage dashboard with demo data</summary>

<p align="center">
  <img src="assets/readme/usage.png" width="452" alt="View the full usage dashboard with demo data">
</p>

</details>

## Choose an account or let Tally pick

Manual keeps you in control. Smart weighs remaining quota and reset times when a new session starts. Usage is read through the official CLIs for your own paid subscriptions.

```sh
ty claude
ty codex
```

<a id="headless"></a>

## Run the Rust CLI without opening Tally

With [Tally installed](#cli-setup), you can leave the menu bar app closed. The Rust CLI, `ty`, lets you list managed sessions, check agent integration and validate local hooks from a terminal.

```sh
ty ls --json
ty doctor --json
ty hooks check
```

Use the `windows` array from `ty ls --json` in a script, or run `ty --skill` to get the guide for Claude Code and Codex.

The CLI ships with Tally.app on macOS. Keep the app running in the background for fresh quotas and Smart account selection.

## Make it yours

Thirteen sessions share one Claude account. When it reaches 10%, get one alert from your own script and keep the sessions quiet.

After creating your script, create `~/.tally/hooks.json` with this content, or add the object to its `hooks` array if the file exists. [Hook recipe and sample script](docs/local-hooks.md)

```json
{"hooks":[{"on":"account.low","provider":"claude","run":"~/.tally/hooks/notify"}]}
```

```sh
ty hooks check
ty hooks test account.low
ty warning --threshold 10 --messages off
```

The preview runs no scripts. Add `--run` only to test a script you trust.

### Every way to plug in

| You want | Use | Start here |
|---|---|---|
| Run your own script when a session waits or quota runs low | `~/.tally/hooks.json` | [Local hooks](docs/local-hooks.md) |
| Push signed events to your own URL | `ty events sink set <url> --secret-stdin` | [Wait events](docs/session-wait-events.md) |
| Read quotas and sessions from a script | `ty status --json`, `ty ls --json`, `ty cost --json` | [State fields](docs/status-state-observation.md) |
| Block a launch on your own check | `ty prespawn set '<command>'` | `ty help prespawn` |
| Prepare every new worktree | `.tally/worktree-setup.sh` in your repo | `ty help worktree` |
| Let your agent use Tally | `ty --skill`, the `/tally` command and MCP tools | [Harness guide](docs/harness.md) |

### Control one window

Find its address with `ty ls`. Preview a message with `ty msg t7 "Ready?" --dry-run`, request a Claude restart with `ty restart t7`, or change accounts with `ty switch t7 work`. Replace `t7` and `work` with your address and account. Queued means the request is still pending.

## Install

Open the DMG, drag **Tally.app** into Applications and launch it. In **Settings → Integrations**, install the CLI and the agent tools you want. [More install options](#install-options)

**Tally uses `ty` as its command.** The installer also provides `tally` as a compatibility alias when the name is available. Releases before v0.85.151 ship only `tally`.

<a id="agent"></a>

### Copy this into Claude Code or Codex

```text
Install Tally and its agent integration on this Mac. Keep any existing installation.
If absent, use only the official DMG at https://github.com/jettoai/tally/releases/latest/download/Tally.dmg
Verify the app with macOS Gatekeeper and check Jetto AI, LLC (87Z993GX39) before installing in /Applications.
Stop on a failed check, a conflict or a permission prompt. Never overwrite another ty or tally.
If /Applications/Tally.app/Contents/Helpers/ty exists, run it with install --dry-run --json,
then install --json and doctor --json. Otherwise report the app version and skip integration.
Report app, shortcuts and agent integration separately. Leave sign-in and hook approval to me.
```

<a id="cli-setup"></a>

### Terminal setup with the new app installed

This installs the CLI shortcuts and integrations for Claude Code and Codex without opening Settings. It requires a build that includes `ty`.

```sh
/Applications/Tally.app/Contents/Helpers/ty install
```

Use the same path with `doctor --json` to verify the installation. Once the shortcut is on PATH, `ty --skill` prints the agent guide. Review Codex hooks in `/hooks` and start a new session.

## See where your tokens went

Tally reads local transcripts on your Mac to calculate token counts and list-price costs by project. Run the app once to generate the first report. With the app closed, `ty cost --json` reads the last saved report.

<p align="center">
  <img src="assets/readme/tokens.png" width="452" alt="Tally · See where your tokens went · tokens">
</p>

<details>
<summary>The Spend page</summary>

The Spend page, the one the tab opens on, turns those tokens into money: each project's Claude usage priced at Anthropic's list prices, with the total broken into input, cache write, cache read and output. Codex tokens are counted but left unpriced, since Tally has no price list it trusts for them. `ty cost --json` hands the same figures to your scripts.

<p align="center">
  <img src="assets/readme/spend.png" width="452" alt="Tally · See where your tokens went · spend">
</p>

</details>

## Read-only, on your own paid subscriptions

- Usage comes through the official `claude` and `codex` CLIs (`claude -p "/usage"` and `codex app-server`), so there is no session key or browser cookie to hand over.
- Tally never proxies, shares or resells access, and never logs or sends a token.
- One native Swift app with no Electron; the core that reads conversation transcripts is written in Rust.

<details>
<summary>How it works (and what it never does): every read and the few named writes</summary>

- **Usage via official CLIs.** Usage is read through the providers' **own official CLIs**
  (`claude -p "/usage"` and `codex app-server`), which authenticate with their vendors and manage
  their own credentials. Account discovery checks login attributes.
- **Read-only, with one named exception.** `claude auth login` finishes the OAuth round trip and
  stops there, so a config home Tally created and signed in for you would still meet its first
  session with the first-run wizard: a theme picker, and a request to sign in to the account that
  just signed in. So after a login Tally itself drove (adding an account, or renewing one from a
  card), it merges Claude Code's own note that the wizard is done, `hasCompletedOnboarding`, into
  that one home's state file, and a home Tally creates is seeded with the folder-trust answers you
  already gave on an existing account. A merge, never a replacement; a file it cannot parse is
  refused rather than rewritten; a home that has been through the wizard is left byte for byte.
  Never a credential, and never a scan for other homes to repair.
- **One opt-in root helper, for one purpose.** When a process such as `fseventsd` stays at full CPU, Tally
  writes an evidence file under `~/.tally/logs/process-forensics/`. Capturing `sample` and `fs_usage` of a
  root-owned process needs root, so Settings (or `ty forensics setup`) can install a helper once: the
  system's own password window runs it, Tally never sees the password, and exactly two root-owned files are
  written, `/Library/PrivilegedHelperTools/ai.jetto.tally.forensics` and `/etc/sudoers.d/tally-forensics`.
  The helper takes one process number and runs only those two read-only tools. It stays off until you set it
  up, and `ty forensics remove` (or the Remove button in Settings) takes both files away.
- **One poller, ever.** Only the menu-bar app runs the CLIs (every minute by default,
  relaxable to 2/5/15). The `ty` launcher reads a local snapshot
  (`~/.tally/snapshot.json`: percentages and paths, never tokens), so opening ten terminals
  costs zero extra reads.
- **Your own accounts only.** Multi-account means *your* paid subscriptions on *your* machine.
  Tally does not proxy, share, or resell access, and account switching just launches the
  official CLI with the config directory you already own.
- **Local first, error reports optional and off by default.** Nothing leaves your machine except
  the provider usage reads themselves, the anonymous usage ping below and, only if you turn on
  **Send crash and error reports** in Settings, crash and error reports to Sentry. Those carry the
  stack trace, the app and macOS versions, the Mac model, language and time zone, and the rough
  region Sentry infers from the connection; never your IP address, accounts, usage numbers or file
  contents. Turn it off again in the same place.
- **Anonymous usage ping, on by default.** When Tally starts and about once a day while it runs, it
  sends a random device ID, the app version and which build it is to jetto.ai
  so we can count installs and active users. It never sends your accounts, usage numbers, project
  names or file contents. Like any web request it reaches the server with your IP address and a
  standard User-Agent header. Turn it off in Settings > About (**Send anonymous usage data**) and
  nothing more is sent.
- **A small API for integrations.** Dashboards and scripts talk to Tally through the `ty` CLI;
  there is no socket or server to connect to.
  - `ty status --json` is the read side: every account's remaining windows and resets, plus
    `sessions`, one entry per supervised session with its `pid`, `project`, `state`, `model`,
    `effort` and `taskList` (the task list it writes to). The report carries `"version": 1` and is
    additive only: fields may appear in later versions, never vanish or change meaning.
  - Use `ty msg t7 "Ready?"` for native messages and `ty submit t7 "Ready?"` only for intentional terminal input. Check the address with `ty ls` first.

</details>

### Daily CLI quick start

From this version on, **Set up AI assistant integration** is selected at first sign-in. Choose **Finish and Set Up**, or deselect it and use **Settings → Integrations** later. This installs the agent guide, inbox hooks and Codex north-star hook. Review Codex hooks in `/hooks` and start a new conversation.

Use `ty install`, `ty doctor`, `ty repair` and `ty uninstall` for the same integration. Before the shortcut exists, run `/Applications/Tally.app/Contents/Helpers/ty install`. Add `--dry-run` to inspect without writing. Uninstall keeps separately adapted projects, account data and independent tools. To remove the app too, choose **Settings → About → Uninstall Tally**. Dragging the app to the Trash skips cleanup.

Use `ty uninstall --all` to also remove verified Tally additions to user and project rules. The app uninstaller includes this step and stops if an adaptation cannot be verified.

The app does not change PATH or overwrite Astral's `ty`. If PATH does not select Tally's shortcut, use `~/.local/bin/ty` after verifying it points to the installed Tally app. The existing `tally` backend commands remain available. The optional source script `scripts/install-ty.sh` requires Cargo and an installed backend; it manages its own shortcut and `tally` compatibility alias. The app does not take over that legacy installation.

- `ty claude` and `ty cc` launch Claude. `ty codex` and `ty cx` launch Codex.
- `ty ls` lists sessions, and `ty read t7` reads one.
- `ty msg t7 'text' --dry-run` previews native messaging. `ty message app/codex 'text'` sends through the Codex native queue when the account and thread can be verified, or through the Claude native socket for Claude targets. Without a native address it stops instead of falling back to typing. Sending does not mean the message was received.
- `ty submit t7 'text'` types and presses Return. It refuses dialogs by default. Use `--dry-run` to preview and `--json` for JSON. `--if idle` cannot be combined with `--wait` or `--async`; use `--timeout SECONDS` for waits. `ty submit t7 'text' --async` returns a requestId; `ty wait <request-id> [--timeout SECONDS] [--json]` reports request evidence only. Native messages without receipt evidence remain unconfirmed. Slash commands are Claude-only; use `ty clear` for `/clear`.
- `ty clear t7 --dry-run` previews smart clearing. Clear refuses busy windows, active subagents and unknown state. Confirm the possible account or provider switch, or use `--yes` in scripts. If the preview shows `receiverReady: false`, upgrade the supervisor first. Existing session clear remains available. `ty send` and `ty type` remain compatible.
- `ty --help` shows the daily commands, `ty help <command>` shows one in full, and `ty help --all` lists the backend commands. In Zsh, run `source <(ty completion zsh)` after `compinit` for command and session target completion.

## Features

A one-line map of every feature; the full write-up lives in [docs/features.md](docs/features.md).

| Where | What you get |
|---|---|
| [The dashboard](docs/features.md#the-dashboard) | Account pool and forecast, usage advisor, menu bar strip, pinnable glass panel, card and list densities, token usage by project, reset times, login health, Codex reset banking |
| [The session board](docs/features.md#the-session-board) | Every conversation as a card, blocked states, the red dot, per-session CPU and memory |
| [The launch control plane](docs/features.md#the-launch-control-plane) | Smart pick, cap handoff, moves on `/clear`, early start, `ty type`, worktrees, reload, and the `ty` CLI with `ty status --json`, status line, Claude Code skill, shell shims and harness tools |
| [The chrome](docs/features.md#the-chrome) | Six app languages, native Swift with one third-party dependency |

## FAQ

<details>
<summary>How do I see usage limits for several Claude Max accounts in the macOS menu bar?</summary>

Sign each account in to Claude Code under its own config directory (for example
`CLAUDE_CONFIG_DIR=~/.claude2 claude`, then log in). Tally finds every `~/.claude*` login and
every Codex install, shows each account's 5-hour, weekly and top-model windows on its own row, and
pools each provider's accounts into one budget in the menu bar.

</details>

<details>
<summary>Is Tally a proxy or an account-sharing tool?</summary>

No. Tally does not sit between Claude Code and Anthropic, and it does not proxy, share or resell
access. It reads each account's usage through the official CLIs, and `ty claude` starts the
official CLI with the config directory of the account that has the most room. Every account is
your own paid subscription on your own Mac.

</details>

<details>
<summary>How is Tally different from ccusage or other usage trackers?</summary>

Tools like [ccusage](https://github.com/ryoppippi/ccusage) are terminal CLIs that estimate token
spend from local logs. Tally is a native menu bar app that shows the quota windows the vendors
actually enforce (5-hour, weekly, top-model) for every Claude and Codex account at once, and adds a
launcher that acts on those numbers. The
Tokens view covers the "how much did I burn, and on what" question too, per project, straight
from the local transcripts, with no dollar guessing. And the session board goes a level deeper
than ccusage and other usage meters: every running session as a card, who is blocked waiting on you, and what each
one is costing the machine, down to the process holding the memory. Read-only, on your own paid
subscriptions.

</details>

<details>
<summary>How is Tally different from CodexBar, Claude Usage Tracker or Usage4Claude?</summary>

As of October 2026 they are all native menu bar meters, and several of them now show more than one
account. What Tally adds: usage is read only through the official `claude` and `codex` CLIs, so
there is no session key or browser cookie to provide; each provider's accounts are pooled into one
budget with a forecast of when it runs dry at your pace; and `ty claude` picks the account for
each new session by remaining quota and reset time, then resumes the same conversation on the next
account if one hits its cap. CodexBar covers more providers (Cursor, Copilot, Gemini and others),
so if you use one account across many AI tools it may fit you better.

</details>

<details>
<summary>How does Tally handle Keychain access?</summary>

Usage comes through official CLIs, and account discovery probes attributes only. The Claude login
deadline reader also reads a credential document, but skips access when its preflight detects a
locked Keychain or does not establish that the reader is trusted; the deadline stays unknown.
Keychain state can change between that check and the read, so a permission prompt is still possible.
Signing in remains the official CLI's job; Tally's sign-in flow does not directly modify credentials.

</details>

<details>
<summary>What happens when every account is capped?</summary>

Nothing dramatic: the dashboard shows it, `ty claude` warns and launches the bare CLI, and
auto-handoff stays put rather than looping.

</details>

<details>
<summary>Does auto-handoff lose my conversation?</summary>

No: it resumes the same session transcript on the next account (additively; your original
transcript is never modified). An interrupted tool call may re-run once after the switch.

</details>

<details>
<summary>Will the status line integration break my custom status line?</summary>

No. Your own command keeps running exactly as before, fed the same session JSON; Tally only
appends its signal, skips the account name if you already show one, restores your original
registration byte-for-byte on removal, and falls back to running your command directly if the
tally binary ever disappears.

</details>

## Requirements

- macOS 14+
- [Claude Code](https://claude.com/claude-code) and/or Codex CLI (`~/.codex`). If this Mac has
  neither yet, the window Tally shows the first time you open it installs one for you and walks
  you through signing in.
- A second Claude account: **Settings → Accounts → Add an account**. (Advanced: it is just an
  extra config dir, so `CLAUDE_CONFIG_DIR=~/.claude2 claude` and logging in works too.)

## Install options

Download the latest notarized DMG from [Releases](https://github.com/jettoai/tally/releases/latest),
drag **Tally.app** into Applications, and launch it. Updates arrive automatically in-app.

<details>
<summary>Build from source instead</summary>

```sh
brew install xcodegen   # once
git clone https://github.com/jettoai/tally && cd tally
xcodegen generate
xcodebuild build -project Tally.xcodeproj -scheme Tally -configuration Release -destination 'platform=macOS'
xcodebuild build -project Tally.xcodeproj -scheme TallyCLI -configuration Release -destination 'platform=macOS'
```

</details>

**Settings → Integrations** installs each piece
with one click and a clean removal, with an Install all switch over the set: the CLI tool, the
shell shims (bare `claude` / `codex` follow your policy), the status line signal, the session
board's notification hook, the subagent-count hooks, the quota warning hooks, and the Claude Code
skill with its `/tally` command. Every hook row keeps the same
promise: whatever you already had registered on that event keeps running, and removal takes out
only Tally's own entry. Sharing an existing account's harness has a row here too, deliberately
left out of Install all: that one moves conversations between config homes, and a press meaning
"turn everything on" may not also mean that.

How the shims differ from `ty claude`: with the shims installed and Claude's Launch account
setting on anything but Off, typing plain `claude` picks an account before it starts. `ty claude` (the
`c` and `cc` aliases below) does two more things a shim cannot. When an account hits its usage
limit, the conversation moves to another account on its own; if no other account has room yet, it
stays put and retries every 15 seconds. And `--continue` reopens, by its id, the conversation
Tally last watched in this directory, which is one run through `ty claude`; only when there is
no such record, or its conversation is gone, does it fall back to the newest conversation there,
however that one was opened.

Optional shell aliases:

```sh
alias c='ty claude'
alias cc='ty claude --continue'
```

## Localization

Tally ships in English, 繁體中文, 简体中文, 日本語, 한국어, and Türkçe, switchable live from Settings
with no relaunch. Every string lives in one Xcode String Catalog
([`Tally/Resources/Localizable.xcstrings`](Tally/Resources/Localizable.xcstrings)). To add a
language, fill in its catalog column, register its code in `AppLocale.supported` and
`project.yml`, and add its native name to the Settings language picker. The bar is "reads like the OS, not
like a translation"; corrections to existing languages are as welcome as new ones.

## Contributing

Issues and pull requests are welcome. To get building, follow "Build from source" above; two
conventions keep the project healthy:

- `project.yml` is the single source of truth; `Tally.xcodeproj` is generated by XcodeGen and
  never edited by hand.
- New user-facing strings go through the `L("…")` helper and the String Catalog, with all six
  languages filled in.

Keep each PR to one intent, and put the why in the description.

## Acknowledgments

Tally builds on a trail mapped by some excellent projects:

- [ccusage](https://github.com/ryoppippi/ccusage) pioneered turning Claude Code's local logs into
  usage insight, and showed how much developers want to see their numbers.
- [OpenUsage](https://github.com/robinebers/openusage) and
  [AIUsage](https://github.com/sylearn/AIUsage) proved the at-a-glance menu bar meter; Tally
  exists because we wanted that glance across many accounts at once.
- [Sparkle](https://sparkle-project.org) powers the in-app updates.

## License

[MIT](LICENSE) © [jetto](https://jetto.ai)

<p align="center"><sub>Free and open source · by <a href="https://jetto.ai">Jetto</a> · a macOS menu bar AI usage monitor for Claude and Codex rate limits</sub></p>
