# `tally session window-status` (version 1)

A read-only, versioned answer to one question: is the supervised Codex window a conversation was
opened in still there? It exists so a caller (a board that asked a question in that window) can
tell "the window is mid hand-off" apart from "the window has ended", which a session roster cannot:
both can produce a valid, empty roster.

## Window identity

A supervised Codex window gets a window id (a UUID) the first time a supervisor starts it. The id
survives the two ways one window replaces its own process image: a Codex account hand-off
(`tally account <codex account> --session <pid>`, or an automatic usage-wall move) and a
Codex-to-Codex `tally session clear`. Every child generation still gets its own pid, start time and
launch nonce. A new supervisor always starts a new window, even when it resumes the same thread.

The supervisor keeps one record per window at `~/.tally/codex-windows/v1/<windowId>.json`, written
atomically, in one of four phases:

| Phase | Written when |
|---|---|
| `starting` | a new window registers, before its child has proved it can receive input |
| `ready` | the current child is bound by the session hook and has been published as able to receive input |
| `transitioning` | the child is being ended for a hand-off or a Codex-to-Codex clear |
| `closed` | the supervisor itself reaped its own child (`waitpid` returned that pid) and nothing continues the window; also when a clear reopens the window as another provider |

Only the supervisor writes `closed`. A supervisor killed outright, a power loss, or an exec that fails
during a transition writes nothing, and the query answers `unknown`. Closed records are kept for 30
days and removed by the next supervisor start after that.

## Command

```sh
tally session window-status --version 1 --sid <thread-uuid> --cwd <dir> --window-id <window-uuid>
tally session window-status --version 1 --sid <thread-uuid> --cwd <dir> --capture
```

- `--version` is required and must be `1`.
- `--sid` is the conversation's thread UUID and `--cwd` the directory the question was asked in. Both
  are echoed back in `origin` and are never used to search for another window.
- `--capture` is run from inside the window (by a process descending from its Codex child). It proves
  the caller belongs to the live generation, that the generation's hook binding names `--sid`, and
  returns the window id in `origin.windowId`. It can do so before the window is ready.
- `--capture` and `--window-id` are mutually exclusive. With neither, the answer is
  `unknown / origin_id_missing`, so questions stored before window ids existed can still be asked.

The query reads only what it needs (the window record, the supervisor's monitoring, presence and
binding files, the rollout file's inode and size, kernel process start times). It writes nothing.

## Output

One UTF-8 JSON object on stdout, exit code 0, for every state:

```json
{"version":1,"state":"online","reason":"window_ready","origin":{"provider":"codex","sid":"11111111-1111-4111-8111-111111111111","cwd":"/fixture/repo/subdir","windowId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"},"identity":{"windowId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","supervisorPid":401,"supervisorStartedAt":"1700000000000001"},"current":{"sid":"11111111-1111-4111-8111-111111111111","childPid":402,"childStartedAt":"1700000000000002","home":"/Users/me/.codex","cwd":"/Users/me/repo"}}
```

- `state`: `online`, `unknown` or `confirmed_closed`.
- `reason`: see the table below.
- `origin`: `provider` (always `codex`), `sid`, `cwd`, and `windowId` when one was given or captured.
- `identity`: present when a window record was read: `windowId`, `supervisorPid`,
  `supervisorStartedAt`.
- `current`: present only when `online`: the verified `sid` the window is bound to now, `childPid`,
  `childStartedAt`, and where a delivery to this window lands: `home`, the account home the window
  runs on now (it changes with a hand-off), and `cwd`, the directory the window's own Codex child
  reported at session start (resolved, never the caller's `--cwd`). `home` and `cwd` are optional
  fields added within version 1; `cwd` is absent when the child reported none. `sid` can differ from
  `origin.sid` after a clear that opened a new conversation in the same window; compare them if that
  matters.
- `closedAt` and `evidence`: present only when `confirmed_closed`. `closedAt` is when the supervisor
  wrote the `closed` record, ISO 8601 UTC with milliseconds (`2025-12-01T00:00:00.250Z`); `evidence`
  is `supervisor_closed_record`, the only source a closed answer rests on. Optional fields added
  within version 1.
- Start times are decimal microsecond strings.

`online` means that at the moment of the query the original window exists and its current
generation has published that it can receive input. A window running a turn can be online.
Whether a later delivery lands is for the delivery's own receipt to say.

| Reason | State | When |
|---|---|---|
| `window_ready` | `online` | record, monitoring, presence, both process generations, the hook binding and the rollout all agree, and read the same twice |
| `transitioning` | `unknown` | a hand-off or Codex-to-Codex clear is in progress and the supervisor is alive |
| `window_ended` | `confirmed_closed` | the window record says `closed` |
| `binding_unverified` | `unknown` | the rollout the window was proved on was replaced, truncated or removed, or the receive capability was revoked |
| `monitor_unavailable` | `unknown` | the supervisor or child is gone or is another process, presence or monitoring is missing, or the current generation has not proved itself yet |
| `binding_missing` | `unknown` | the current generation has no hook binding |
| `read_failed` | `unknown` | a needed file or process reading could not be read or decoded |
| `origin_id_missing` | `unknown` | no window id was given, or `--capture` found no window to vouch for |
| `window_not_found` | `unknown` | no record under that id (never published, lost, or expired after 30 days) |
| `identity_conflict` | `unknown` | readings contradict each other, or changed between the two reads |

Errors: exit code 2 with `{"version":1,"error":{"code":"invalid_arguments"}}` (a missing, malformed,
repeated, unknown or conflicting flag) or `{"version":1,"error":{"code":"unsupported_version"}}`.
Exit code 1 means the answer could not be written.

## Compatibility

- Version 1 may gain optional fields. Readers ignore fields they do not know. Changing a field's
  type, meaning or whether it is required means a new version.
- Callers should treat a missing command (an older Tally), a non-zero exit, a timeout, invalid JSON,
  an unsupported version, or an unknown state or reason as `unknown`. Concretely:
  - an older Tally answers `tally session window-status` with its session usage on stderr, nothing
    on stdout and exit code 2; a missing `tally` fails to start. Both read as `unknown`.
  - run the query with a deadline (a few seconds); a query that has not finished by then reads as
    `unknown`, and the caller kills it.
  - any non-zero exit reads as `unknown`, even when stdout holds JSON (an exit code 2 error object
    included).
  - stdout that is not one JSON object, has no `version`, or has a `version` other than `1` reads as
    `unknown`.
  - a `reason` not in the table above, or a `state` that is not the one the table gives that reason,
    reads as `unknown`.
- Supervisors older than this command write no window id; a window they run answers `unknown`.

## Replay data

`tests/supervisor/fixtures/window-status-v1.jsonl` holds the version 1 contract as data, one case per
line, so a caller can replay the same evidence this repository tests against:

- A query case has `case`, `argv` (after the `tally` executable), `setup`, `expectedExit` and
  `expectedJSON`. `setup` is the files to lay out before the query: `record` (or `recordRaw`, bytes
  that are not a record) at `~/.tally/codex-windows/v1/<windowId>.json`; `monitoring`, `presence`
  and `binding` at `~/.tally/supervisor-state/<supervisorPid>.monitoring`, `<supervisorPid>` and
  `<supervisorPid>.codex-binding`; `removeRollout` to delete the rollout file after its inode and
  size were taken; and `live`, which of `supervisor` and `child` must be a running process (any
  other pid is one that is not running).
- Placeholders: `"{name:n}"`, quotes included, is replaced by a bare number, and `{name}` anywhere
  else by text. Names: `sid`, `cwd`, `windowId`, `supervisorPid`, `supervisorStart`, `childPid`,
  `childStart` (start times are kernel start times in microseconds), `rollout` (the rollout file's
  path), `rolloutInode`, `rolloutSize`.
- A consumer case has `consumer: true`, `simulate` (`stdout`, `stderr`, `rc`, `sleep` seconds before
  exiting, or `missing` for a command that does not exist) and `expectedState`, the reading the rules
  above give.

Every reason, both exit code 2 errors, a record written by a newer supervisor with fields this
version does not know, and each consumer rule above has at least one case.
`tests/supervisor/windowstatuscontract.py <tally>` runs every query case through the given binary in
an isolated home (real processes for `live`, the tree compared before and after each query) and
holds the reference consumer reading; `tests/supervisor/windowstatuschecks.swift` replays the same
query cases in-process.

## Later

- Not part of version 1: a board that asks a question should call `--capture` when the
  question is opened and store the window id with the question, then pass it with the original
  `sid` and `cwd` when it asks whether the window is still there.
