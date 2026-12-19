# Local event hooks

**Requires Tally 0.85.151 or later.** Use the app, supervisors and `ty` from the same version. An older running supervisor will not start emitting events until its window restarts.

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

The program receives one JSON line on standard input. Values inside `fields` are strings and may be absent. A local account ID may identify an account. Only forward data you intend to share. Events run asynchronously, so a switch and its relaunch may arrive in either order.

```json
{"version":1,"test":true,"kind":"account.low","fields":{"provider":"claude","account_id":"example","window":"weekly","cycle":"2000000000","threshold":"10","remaining_percent":"10"}}
```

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

For automation, `ty reload --session <supervisor-pid> --json` and `ty account work --session <supervisor-pid> --json` also accept `--project <directory-or-name>` in place of `--session`. The project must resolve to exactly one eligible window.

Inspect `result`, `reason` and `session` in the JSON receipt. A `queued` result confirms a request was written. The session identifies the original window and its processes. It can be null on refusal. The `requestId` is local to that request and cannot be passed to `ty wait`. A spawn event confirms a process started. Check the target window to verify the conversation resumed before taking further action.
