# Local event hooks

**Requires Tally 0.85.151 or later.** Use the app, supervisors and `ty` from the same version. An older running supervisor will not start emitting events until its window restarts. The relaunch fields and `session.relaunch-refused` below need 0.85.152.

A hook runs a program you own when something changes. For example, 13 Claude sessions using one account can share one low-quota alert. You can keep the alert in a file, show a macOS notification or connect your own notifier. Hooks are optional. No configuration is read from the current project.

## Try one alert

1. Create the directory with `mkdir -p ~/.tally/hooks`. Save this example as `~/.tally/hooks/notify`, using a different filename if you already have a script there.

   ```sh
   #!/bin/sh
   set -eu
   umask 077
   /bin/cat >> "$HOME/.tally/quota-events.jsonl"
   /usr/bin/osascript -e 'display notification "A Claude account is running low." with title "Tally"'
   ```

2. Run `chmod 700 ~/.tally/hooks/notify`. In Settings → Integrations, find the local hook configuration, or create `~/.tally/hooks.json` yourself. If the file already exists, append the object to its `hooks` array.

   ```json
   {
     "hooks": [
       {"on": "account.low", "provider": "claude", "run": "~/.tally/hooks/notify"}
     ]
   }
   ```

3. Run `chmod 600 ~/.tally/hooks.json`. Check the configuration and preview the sample on stdout.

   ```sh
   ty hooks check
   ty hooks list
   ty hooks test account.low
   ```

4. After reviewing the program, run `ty hooks test account.low --run`. This executes all matching programs with test data, including the notification above. Look for a line with `"test":true` in `~/.tally/quota-events.jsonl`. Notification visibility depends on macOS settings. Tests do not consume a real alert. For a Codex sample, try `ty hooks test wait.opened --provider codex`.

5. Save your current preferences with `ty warning --json` for reference. In Settings → Launch, choose Claude quota warnings, or run `ty warning --threshold 10 --messages off`. This keeps local hooks active while silencing the in-session quota messages. It does not change account selection.

Use `advice` for actionable messages, `status` for a short reading or `off` to mute them. The threshold accepts integers from 0 to 15, with 0 meaning exhaustion only. To restore the defaults, run `ty warning --threshold 15 --messages advice`. To disable the hook, remove its object from the array. An empty array disables all local hooks.

## Event reference

| Event | When it fires |
| --- | --- |
| `wait.opened`, `wait.updated`, `wait.resolved` | A supervised Claude or Codex session records a change to a wait for human input. |
| `session.ended` | The wait event stream records the end of a session. |
| `account.low` | A supervised Claude session observes effective remaining quota at or below the configured threshold. |
| `provider.exhausted` | A capped Claude session enters a wait with no eligible destination. Some accounts may still have reserved or otherwise unavailable capacity. |
| `session.relaunched` | A Claude supervisor starts a replacement process. |
| `account.switched` | That replacement starts on a different Claude account. |
| `session.relaunch-refused` | A relaunch Tally planned is held, not ended: your pre-spawn check rejected it, or the window's conversation is not confirmed yet. It is retried later, and `session.relaunched` follows once it happens. |

The program receives one JSON line on standard input. Values inside `fields` are strings and may be absent. A local account ID may identify an account. Only forward data you intend to share. Events run asynchronously, so a switch and its relaunch may arrive in either order.

```json
{"version":1,"test":true,"kind":"account.low","fields":{"provider":"claude","account_id":"example","window":"weekly","cycle":"2000000000","threshold":"10","remaining_percent":"10"}}
```

### Relaunch fields

`session.relaunched` and `account.switched` carry the same fields. A field that does not apply is absent, never empty. Field names are snake_case, so `fromAccount` in a request reads `from_account_id` here.

| Field | Meaning |
| --- | --- |
| `session` | The supervisor pid. It stays the same across relaunches. |
| `child_pid` | The pid of the new process. Compare it with the `session.childPid` an earlier receipt carried to tie a receipt to its relaunch. |
| `account_id`, `to_account_id` | The account the new process runs on. |
| `from_account_id` | The account the replaced process ran on. Absent when there was none. |
| `reason` | The word in `handoff.log`: `manual-switch`, `cap-handoff`, `auto-select`, `cap-fallback`, `follow`, `self-update`, `herdr-recheck`, `degraded`, `fallback`, `reload`, `safeguard`, `model`, `pin`, `window-repick`, `turn-boundary` or `clear-boundary`. A move that cleared a session pin reads `pin-cleared-` followed by one of these. Absent when no handoff explains the relaunch. |
| `resumed` | `true` when the new process continues the conversation, `false` when it starts without it. |
| `fresh_reason` | Only with `resumed` `false`: `clear` (an empty window was asked for), `second-head` (the conversation is held by another window, so this one starts a fork) or `no-conversation` (nothing confirmed which conversation to carry). |

`tally status --json` adds `relaunchedAt` to each Claude session: when that supervisor last replaced its child, as an ISO 8601 time. It is absent for a session that has not been relaunched, and for a supervisor older than 0.85.152.

There is no `request_id`. A request receipt's `requestId` is not recorded where the supervisor can read it, so match a receipt to its relaunch by `session` and a changed `child_pid`.

`session.relaunch-refused` carries `session`, `state` (`held`), `kind`, `reason`, `from_account_id` and `to_account_id`. `kind` is `pre-spawn` when your pre-spawn check rejected the move, or `identity` when the window's conversation is not confirmed yet. It is sent once per held move. A refusal that a command reports to its caller, such as a refused `ty switch`, is in that command's receipt and sends no event.

For low quota, supervisors share a claim per account, quota window and reset time. Small reset shifts of up to two minutes are ignored. When reset information is missing, suppression lasts an hour. Claims are recorded before execution. Delivery is best effort, with no automatic retries. A failed script may miss an alert.

## Execution and permissions

- Use an absolute executable path or a path starting with `~/`. Put arguments inside your own script. Tally does not evaluate a shell command. The optional provider filter accepts `claude` or `codex`.
- Use regular files owned by your user, with no group or other write access. Keep parent directories private. Invalid entries prevent the configuration from loading. The limit is 32 entries and 64 KiB.
- Each program runs as your user in your home directory, with `HOME`, `PATH=/usr/bin:/bin` and `TALLY_HOOK_ACTIVE=1`. Use absolute paths for additional tools. Output is discarded. Tally stops waiting and terminates the direct child after three seconds. Trust the program before enabling it.
- Hooks observe events. Their output cannot approve actions or steer the supervisor. They are independent of provider permission hooks and the existing wait event feed.

## Control one window

Find a unique current address with `ty ls`. Replace `t7` and `work` with your target and account. Run only the action you intend.

| Action | Command |
| --- | --- |
| Request a supervised Claude restart | `ty restart t7 --json` |
| Request a specific account | `ty switch t7 work --json` |
| Ask for automatic selection where supported | `ty switch t7 --auto --json` |

`tally status --json` lists `supportedActions` per session: what can be requested from outside that session. Four are addressed with `--session <supervisor-pid>` (or `--project`): `account` (`tally account <name> --session <pid>`), `send` (`tally session send --session <pid>`), `clear` (`tally session clear --session <pid>`) and `reload` (`tally reload --session <pid>`). `model` has no `--session`: `tally model <model>` finds the window by the directory you run it in, and refuses when more than one window runs there. The window address works for `ty switch`, `ty restart`, `ty send` and `ty clear`.

For automation, `ty reload --session <supervisor-pid> --json` and `ty account work --session <supervisor-pid> --json` also accept `--project <directory-or-name>` in place of `--session`. The project must resolve to exactly one eligible window.

Inspect `result`, `reason` and `session` in the JSON receipt. A `queued` result confirms a request was written. The session identifies the original window and its processes. It can be null on refusal. The `requestId` is local to that request and cannot be passed to `ty wait`. A spawn event confirms a process started. Check the target window to verify the conversation resumed before taking further action.
