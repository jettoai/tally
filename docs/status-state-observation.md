# `tally status --json`: `stateObservation`

Each row of `sessions` that comes from this Mac carries a `stateObservation` object. The JSON `version` stays 1:
fields are only ever added.

| field | meaning |
|---|---|
| `source` | `claude_native` or `codex_native` (the provider's own state record, written by the supervisor), or `none` when the window has no state record |
| `observedAt` | when the source last saw the window; absent while the record carries no per-tick time |
| `stale` | the reading is missing, so `state` and `stateSince` say nothing |
| `detailCode` | the finer label the record already carries (`card`, else `noticeType`) |
| `reasonCode` | which evidence made the judge call this state (below) |

`reasonCode` is chosen by the judge in the same branch that picks the card (`claude-state/src/judge.rs`
`evaluate`, `claude-state/src/codex/judge.rs` `observe`); it is never derived from the card afterwards. A row with no
state record, or a record written before the field existed, reads `evidence_unavailable`. The supervisor only rewrites a
record when something in it changes, so a reason can lag the window by up to one change.

## Claude

| `reasonCode` | card | evidence |
|---|---|---|
| `registry_permission_confirmed` | permission | Claude Code's session registry says `waiting` for a permission prompt |
| `registry_question_confirmed` | question | the registry says `waiting` for `input needed` |
| `registry_local_menu` | unknown | the registry says `waiting` for a menu a slash command opened |
| `registry_dialog_unlabelled` | unknown | the registry says `waiting` with a label (or build) this code does not know |
| `transcript_question` | question | the transcript holds an unanswered `AskUserQuestion` or plan approval |
| `notice_unconfirmed` | unknown | a hard hook notice fired, the registry has not confirmed it, and it is under a minute old |
| `login_failed` | loginFailed | a login failure for this window's account that no later success cleared |
| `background_present` | runningWithBackground | background work is present (registry `shell` or the roster) |
| `registry_busy` | running | registry status `busy` |
| `registry_idle` | idleReady | registry status `idle` |
| `registry_status_unrecognized` | unknown | a fresh registry reading with a status this code does not know |
| `evidence_stale` | unknown | a registry reading exists but is older than 30 s or belongs to another child |
| `evidence_unavailable` | unknown | no registry reading at all |

## Codex

| `reasonCode` | card | evidence |
|---|---|---|
| `osc_permission` | permission | Codex reported a blocked permission dialog on its terminal output and has not withdrawn it |
| `osc_question` | question | the same for a question dialog |
| `osc_auth` | question | the same for sign-in |
| `osc_working` | running | Codex reported `working` |
| `rollout_open_turn` | running | the bound rollout holds a turn that has not ended |
| `osc_fresh_idle` | idleReady | Codex's first idle report of a fresh launch, before any turn |
| `rollout_turn_ended` | idleReady | the rollout is read to its end and its last turn ended |
| `background_unknown` | unknown | idle, but the rollout holds a call that may have left work running |
| `rollout_incomplete` | unknown | a rollout line is half read or unreadable, so nothing may be concluded |
| `permission_hook_pending` | unknown | a permission hook fired and no turn record has closed it |
| `evidence_unavailable` | unknown | Codex has said nothing usable yet |

