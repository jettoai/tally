# Claude to Codex harness

Tally provides the installer, command-hook adapter, workflow skill, drift inspection,
and offline inbox. Your Claude instructions, scripts, skills, and review policy are
the source data. No separate Python runtime or copy of the author's personal harness
is needed to run these product features.

In this unreleased version, **Set up AI assistant integration** is selected at first sign-in. Choose **Finish and Set Up**, or deselect it and use **Settings → Integrations** later. This installs the agent guide, inbox hooks and Codex north-star hook. Review Codex hooks in `/hooks` and start a new conversation.

Use `ty install`, `ty doctor`, `ty repair` and `ty uninstall` for the same integration. Before the shortcut exists, run `/Applications/Tally.app/Contents/Helpers/ty install`. Add `--dry-run` to inspect without writing. Uninstall keeps separately adapted projects, account data and independent tools. To remove the app too, choose **Settings → About → Uninstall Tally**. Dragging the app to the Trash skips cleanup.

The bundled commands create the available shortcuts under `~/.local/bin`.
`ty doctor --json` reports the tools state, changed paths, shortcut and alias
status, whether the directory is on PATH, and the number of separate adaptation
receipts. A successful inspection can still report `incomplete`. Repair preserves
modified guides and may require manual review. Use `ty uninstall --all --dry-run` to inspect the count of separately recorded
adaptations. The preview does not perform a removal or certify that every path
can be changed. `ty uninstall --all` also removes verified Tally additions to
user and project scopes. The app uninstaller uses the same mode. A mismatched
account, project outside the home directory, modified guide, or unreadable
receipt can require manual review before the app can move to the Trash.
Review a specific scope with `ty harness status`.

The app does not change PATH or overwrite Astral's `ty`. If PATH selects another
command or none, verify the shortcut points to the installed Tally app and use
`~/.local/bin/ty`. Existing `tally` backend commands remain available. The optional
source script `scripts/install-ty.sh` requires Cargo and an installed backend; it
manages its own shortcut and `tally` compatibility alias. The app does not take over
that legacy installation.

Claude skills are installed in detected account homes; Codex uses `~/.agents/skills`.
Shared destinations are written once. Ask either assistant to adapt your Claude
harness to Codex; the current directory and request determine the relevant scope.
The skill's installation folder does not select that scope. Installing the integration
does not automatically adapt policy in your projects.

For an explicit pair of homes, the CLI provides `tally harness tools install|remove|status`
with `--source-home` and `--target-home`. `tools status` without home options inspects
the recorded installation, including homes installed together by the app. Likewise,
`tools remove` without home or skills options removes the recorded installation.
With explicit options, the resolved homes and skills root must match the receipt;
a mismatch is rejected before any installation files are changed.

Adaptations have their own preview and receipt. New installations add concise
AGENTS.md guidance and the product workflow skill. They register no source hooks,
create no source-skill links, and add no SessionStart adapter. Native Codex tools
remain the default workflow; load relevant skills on demand. The separate tools
integration adds one Codex SessionStart hook per Codex home that reads the project
north star (see "Project north star in Codex").

During explicit assistant setup, read the applicable source CLAUDE.md and existing
target instructions once, then distill useful shared principles into concise target
AGENTS.md instructions. The CLI writes generic guidance; it does not infer or copy
user policy. Write distilled rules before the final plan and install so observations
include them. Preserve an existing generated marker block.
Do not copy the complete source or require reading it at the start of each session.
Claude-specific orchestration and the author's private policies are not defaults.

## Optional Codex-native model roles

When requested or needed by the user's existing workflow, the skill guides an
assistant in adapting that workflow to native roles. Role responsibilities,
dispatch criteria, context sharing, review policy, and model choices belong to
the user. Tally does not prescribe a role hierarchy or require delegation.

Parent dispatch instructions belong in the applicable AGENTS.md. Native role
TOML files live under the selected Codex account's `agents/` directory, or the
project's `.codex/agents/`. A role defines `name`, `description`, and
`developer_instructions`; pin both `model` and `model_reasoning_effort` when a
particular pair is required. Omitted values can inherit, and support depends on
the current client. See the
[official Codex custom-agent documentation](https://learn.chatgpt.com/docs/agent-configuration/subagents#custom-agents).

Keep configuration sources distinct. For a parent launched through Tally, typed
options win over a project profile, then app defaults. Injected options can
override the parent's `config.toml` defaults. A child's explicit model and effort
in its custom-agent TOML take precedence for that child. An active conversation's
selection does not establish the default for a new one. Adaptation changes only
the authorized scope and checks effective settings against native runtime evidence.

The CLI installer, skill updater, and remover do not create or replace native
model configuration or agent files. Assistant-authored roles remain user-owned
after removal. `harness status` observes the adapter inventory, not these native
model settings. Configured roles, actual child model selection, dispatch adherence,
and task quality require separate evidence; report unavailable evidence explicitly.
Use `tally harness record` for evaluations, as described below.

## Install an adaptation

Inspect a plan before installing:

```sh
tally harness plan --source-home /path/to/claude --target-home /path/to/codex
tally harness install --source-home /path/to/claude --target-home /path/to/codex
tally harness status --source-home /path/to/claude --target-home /path/to/codex
tally harness remove --source-home /path/to/claude --target-home /path/to/codex
```

The plan lists `hooks` (including unsupported forms), `skillCandidates`,
`selectedHookIDs`, and `selectedSkillNames`. `links` lists the selected source-skill
links that installation will own. A preexisting matching foreign link is not adopted.
Opt in to individual items by repeating `--hook <plan-id>` and `--skill <name>` on
both `plan` and `install`, using the same locations and selections:

```sh
tally harness plan --hook <hook-id-from-plan> --skill <source-skill-name>
tally harness install --hook <hook-id-from-plan> --skill <source-skill-name>
```

Unknown IDs, unsupported hooks, and unknown skill names are rejected before writes.
With no item options, an existing installation retains its recorded selections,
including legacy registrations. Explicit options specify the complete selection;
a smaller selection can be migrated in place as described below; adding selections
requires removal and installation. An upgrade or status check
does not silently remove or re-enable hooks or skills.

The default scope is `user`. Home defaults come from `CLAUDE_CONFIG_DIR` and
`CODEX_HOME`, falling back to `~/.claude` and `~/.codex`. `--skills-root` defaults to
`~/.agents/skills`, and `--state-root` to `~/.tally/harness`. Options take absolute paths.
For a project, add `--scope project --project /absolute/checkout` to these commands.
Project scope requires an accessible git checkout. The plan's `projectGitVisible`
array lists proposed destinations not ignored by git, including tracked files.
Review those paths and add `--confirm-git-visible` to `install` when authorization
covers them. A failed git inspection is an error, not an empty safe list.
Project skills go in that checkout's `.agents/skills`; instructions go in `AGENTS.md`.
Removing the app integration does not remove previous user or project adaptations;
use `tally harness remove` with their explicit locations.

## Integration and adaptation capabilities

| Capability | Installed behavior | Separate verification |
| --- | --- | --- |
| Command hooks | Only individually selected protocol candidates are registered | Source script behavior, native trust, and target tool availability |
| Source skills | Only individually selected folders are linked into `.agents/skills` | Claude-specific Task, Monitor, model routing, and tool assumptions |
| Instructions | A concise AGENTS.md block describes native tools and on-demand setup | Whether the target model follows the intended policy |
| Legacy lifecycle | Existing SessionStart registrations report drift without requiring full source instructions | Full task, review, commit, and authorized deployment behavior |
| Offline inbox | The tools integration installs SessionStart and Stop reminders in both providers | Claim, read, and acknowledge in the actual recipient session |
| Project north star | The tools integration adds a Codex SessionStart hook that reads NORTH_STAR.md from the session's git checkout (including worktrees) on startup, resume, clear, compact, and fork | Native trust in /hooks for each Codex home; whether the model follows the milestone |
| Interactive source approval | Claude handles its own prompts. An ask bridged to Codex stays blocked with a review explanation and, when available, a matching request reference | Native Codex permissions and the user authorization boundary |

The settings inventory includes user `settings.json`, or project `settings.json` and
`settings.local.json`. Plugin-provided and managed hooks are outside this inventory.
Prompt hooks, background hooks, unsupported events, and unsupported matcher forms are
reported as needing separate adaptation. Tally does not copy credentials or managed
policy. The separate tools integration adds inbox reminders to source settings;
adaptation preserves source hook definitions. Harness-owned commands are marked with
`TALLY_HARNESS_ENTRY=1` so a separate state root does not bridge them into itself.
The marker does not grant ownership for removal; exact receipts are required.
Existing direct Tally CLI hooks for agents, quota notifications, artifacts, and
prompt commands (including the legacy switch and model commands) are reported as
Claude-specific integrations requiring separate adaptation. Their source entries
remain intact.

Claude documents `settings.local.json` as project-local, not a second user settings
file. If one exists in the selected user home, the plan reports it for separate
scope inspection. See [Claude settings scopes](https://code.claude.com/docs/en/settings).

Supported command-hook events are SessionStart, SessionEnd, PreToolUse, PostToolUse,
PreCompact, PostCompact, UserPromptSubmit, Stop, SubagentStart, and SubagentStop.
Use a Codex version that supports these native hooks. Review the installed definitions
in Codex `/hooks`; installation itself does not establish native trust. Project hooks
also depend on the checkout's native trust settings. Shared `hooks.json` links keep
their physical file and are written once for the same source and skill destination.
Check trust separately in each account home that uses the shared file.

## Project north star in Codex

The tools integration registers `tally harness tools north-star-hook` as a Codex
SessionStart hook with an empty matcher, so it runs for every session source. Claude
Code is not registered because it reads its own north star hook.

- The hook resolves the session `cwd` with `git rev-parse --show-toplevel`. A worktree
  reads its own checkout, and a subdirectory reads its checkout root.
- When `NORTH_STAR.md` exists there, its text becomes developer context, preceded by
  its path and SHA-256. A symbolic link is followed. The file is read from the
  checkout at every session start; it is never copied into AGENTS.md.
- A directory outside git, a checkout without the file, or a missing `cwd` produces no
  output and exit 0.
- A file that exists but cannot be read (permissions, a directory, a broken link,
  invalid UTF-8, or larger than 256 KiB) exits 1 with a message that starts with
  `Tally north star:` and names the path. Codex shows the failure and the session
  continues.

Existing tools installations gain the hook by running `tally harness tools install`
again. Without home options it uses the recorded homes. The upgrade adds the
registration once per Codex hooks file, keeps every other hook, saves the previous
receipt and hook files under `tools/upgrades/`, and writes nothing when the hook is
already registered. `tools status` reports `northStarHook`. Trust the new definition
in `/hooks` in each Codex home. To turn it off, disable that hook in `/hooks`, or set
`hooks = false` under `[features]` to disable all hooks.

## Runtime boundaries

Tally invokes a reviewed command definition with the current contents of its source
script. It supplies Claude-shaped tool data where an adapter exists. Codex multi-file
patches are projected into separate file/hunk events for Edit and Write matchers,
including move destinations, deletions, and empty files. Matchers that also match
`apply_patch`, including empty and `*` matchers, first receive the original event
with its `tool_input.command`, then matching file projections. All representations
share one deadline, and a deny from any of them blocks the operation.
These events are projections,
not a complete reconstruction of every file's post-edit content. A Codex transcript
is exposed as `tally_codex_transcript_path`; it is not passed to a Claude transcript
parser under `transcript_path`.

PreToolUse deny remains deny. A source ask bridged to Codex returns a `[needs-approval]` denial.
The adapter quotes a short diagnostic headline as untrusted data when it passes
the display checks. Keep secrets out of hook output. For Bash, a matching command
fingerprint and mint reference point the user to the pending record in the source
approval log. Verify the command and working directory there. The reference grants
no permission. Tally omits the remaining lines, terminal instructions and context.
It never mints tokens, replays the operation or consumes historical grants.
For a multi-file patch a later hard denial overrides an earlier ask.
Explicit source allow alone abstains, preserving other
gates. A supported updated input is retained for one unprojected command. Invalid
output and source execution failures block PreToolUse and other blocking events.
Execution has a deadline, a private process group, and bounded input/output.

This is a protocol adapter, not a semantic compatibility certificate. A source script
that interprets a Claude transcript, runs Claude-specific review orchestration, or
assumes an unavailable tool needs target-specific adaptation. The installed
`tally-harness` skill guides that work using the user's existing workflow and an
explicit task/oracle. Source review lanes and private policy templates stay in the
source home; Tally does not substitute its author's private review system.

## Drift and removal

Status compares settings, instructions, the source hooks/scripts/skills/rules/
agents trees within the selected scope, and the target skill directory against the installation's observations.
Directory symlinks are recorded without recursively walking arbitrary external trees;
regular-file contents and POSIX modes, including symlink targets, are fingerprinted. Large or unreadable inventories
produce an error instead of a clean status.

An edited script body uses its current contents. A changed command, matcher, timeout,
or event definition requires review and reinstallation. A definitively removed source
entry abstains and reports the stale registration. Missing or invalid manifests return
exit code 2 for blocking events and exit code 1 for other events, with a nonempty error.
Legacy startup checks do not reapply configuration. New adapters do not install startup checks.

Status reports three separate health checks under `health`:

- `entry`: whether each registration's first word, the helper it starts, is an
  existing regular file with an execute bit. `state` is `ok` or `broken`, with
  `problem` set to `missing`, `not-regular-file`, `not-executable`, or `unparsed`
  and a `brokenRegistrations` count. A broken entry changes `state` from
  `installed` to `drift` and adds `entryAction`, because bash refuses such a
  helper with exit code 126 and Codex treats that as a non-blocking hook error:
  the hook protects nothing. Remove the adaptation and install it again with the
  current command line tool. `tally harness tools status` reports the same
  `health.entry` for the tools registrations.
- `definition`: `current`, or `drifted` with the `driftedHookIDs`.
- `nativeTrust`: `verify-in-codex-hooks` when registrations exist. The command line
  tool does not read Codex trust; check `/hooks` in each Codex home.

Remove uses receipts under the selected state root. If a file is unchanged since
installation, its original bytes are restored. If unrelated changes exist, Tally
removes its unchanged registrations or instruction block and preserves those changes.
Modified Tally-owned entries are preserved as conflicts. A partial removal retains its
receipt for inspection and retry. Shared product skills and Tally-created skill links
remain until the last recorded installation using them is removed. Preexisting links
are not adopted for removal. Backups and historical approval records remain in the
state directory after removal.

## Authorization and native permissions

### Migrate an existing installation

`tally harness migrate` uses the same explicit scope and location options as `status`.
It lists recorded hook IDs, their source settings coordinates, current definition
matches, and selected skill names. Each hook row also carries `entry` (the health of
the helper its command starts, as in status) and `definition` (`current`, `drifted`,
`removed`, `unreadable`, or `not-applicable` for the lifecycle registration). Rows
whose entry is not `ok` are not running today; retained entries among them need
`remove` and `install` with the current command line tool, followed by native trust
review. It does not execute source scripts or infer that
a hook is compatible from its command syntax. Inspect the referenced source behavior:
retain useful hard denials, adapt provider-specific behavior, and retire obsolete
workflow entries only within the user's authorized migration scope.

Preview individual retirements, then apply the same selection:

```sh
tally harness migrate --scope user --drop-hook <installed-id> --drop-skill <name>
tally harness migrate --scope user --drop-hook <installed-id> --drop-skill <name> --apply
```

Repeat selectors for multiple entries. Use `lifecycle` as the hook ID for an old
generated startup registration. Explicit project migrations also require
`--confirm-git-visible` after reviewing the preview's paths. No selectors means an
inventory only, and `--apply` without selectors is rejected.

Migration updates the existing receipt and removes only the selected owned hooks
and skill links. It preserves retained hook definitions and positions, foreign
settings, shared links still owned by another installation, and unrelated drift.
It saves the prior receipt, changed file bytes, and link destinations under the
installation's `migrations` directory. Conflicts prevent all target writes; a failed
write attempts rollback and reports any recovery that needs review. Missing entries
can be retired from the receipt without reinstalling them. Repeating a completed
retirement does nothing. Native trust and behavioral verification remain separate.

This command does not install replacement controls or change Codex permissions.
An interactive approval hook needs a verified replacement before retirement. If
that replacement is unavailable, keep the hook active and report the migration as
incomplete. Do not retire a blocking hook to retry an operation it already denied.

### Approval routing

Run `ty approval <provider> --json` to inspect support. A preview models one
source decision. It reads no live session, accepts no command, opens no dialog
and never grants permission. The exit status reports whether the query succeeded.

```sh
ty approval claude --check ask --interactive --json
ty approval codex --check ask --interactive --json
ty approval other-agent --check deny --json
```

| Host | Interactive source ask | Evidence for a native approval reminder |
| --- | --- | --- |
| Claude Code | Leave the original hook with the native host | Confirmed Claude notice or dialog |
| Codex | Block and report the reason | Native OSC permission dialog, independent of the bridged hook |
| Unregistered provider | Block and explain | No reminder adapter |

The default preview assumes a noninteractive host. In that mode asks stay
blocked. A hard denial always wins. A hook firing alone never counts as a
standing dialog. Only a confirmed permission or question can start a reminder.
The edge preview and macOS notification use separate settings and hold times.

New adapters must declare their own confirmation signal in the Rust approval
module, bind it to a live session, and test open, update and resolution. Keep
the source decision separate from observed dialog state. The host owns the
provider identity and interactivity. A hook cannot select them in its payload.

### Native approval limits

Keep user authorization boundaries in concise AGENTS.md instructions. Use native
Codex permission controls for execution, checking the active policy before relying
on an interactive prompt. A noninteractive policy cannot provide that prompt.
See [Codex approvals and security](https://learn.chatgpt.com/docs/agent-approvals-security).
Tally does not change permission settings or treat source-hook output as user authority.

Before selecting a source hook, inspect its approval requirements. Hooks that depend
on interactive approval require a separate native integration. This command adapter
supports hard denials, but does not translate an ask into an approval-token workflow.

The former `tally harness grant` command is removed. Historical approval records are
left in place for inspection but cannot authorize operations. Existing hook registrations
are not automatically removed: an installed hook that returns ask still blocks the
operation with a compatibility explanation. Review migration separately while preserving
existing controls; do not disable a gate to retry an operation it already blocked.

## Native delivery and offline messages

`tally message claude` and `tally message codex` send once through the provider's native
transport. A Claude session can be named the way every other command names one, with
`--project <dir-or-name>`, with `--session <pid>`, or by running the command inside it:
Tally looks that session's socket and transcript UUID up in the roster `tally status
--json` publishes them in, and refuses rather than guesses when it publishes neither.
Codex takes the explicit `--home`/`--thread` address only, nothing publishing which home
and thread a supervised Codex session writes to. `tally type claude|codex` is the other
thing: it types into the terminal and presses Return, which is what answers a permission
dialog or runs a slash command, while a native message touches no keyboard. A successful
socket write or queue operation does not prove that the recipient read or acted on a
message, and neither does a typed line. `tally help` lists the address fields. Use the offline inbox when a session needs a message that survives
restarts and can be explicitly claimed and acknowledged:

```sh
tally inbox post --provider codex --home /account/home --project /checkout --file /absolute/message.txt
tally inbox list --provider codex --home /account/home --project /checkout --all-homes
tally inbox claim --provider codex --home /account/home --project /checkout --id <UUID> --owner <session-UUID>
tally inbox read --provider codex --home /account/home --project /checkout --id <UUID> --owner <session-UUID> --nonce <claim-nonce>
tally inbox ack --provider codex --home /account/home --project /checkout --id <UUID> --owner <session-UUID> --nonce <claim-nonce>
tally inbox status --provider codex --home /account/home --project /checkout --id <UUID>
```

The default inbox root is `~/.tally/inbox`; `--root` selects another directory. Installed
reminders use `inbox` beside the selected harness state directory. Message bodies must
be nonempty UTF-8 and at most 65,536 bytes. A git subdirectory resolves to its checkout
root. Provider, canonical home, and checkout define the mailbox address. The v1 address
hash is compatible with the earlier Python inbox when an existing root is selected.

List and lifecycle reminders contain metadata, not message bodies. Status returns
the claim owner and acknowledgment metadata, never message bodies or claim nonces,
including after recovery or acknowledgment. Claims require an
owner and reads require that owner's nonce. Acknowledgment archives the message and
creates a receipt; `release` returns a claim to pending. Another active session's claim
must not be taken. To recover an abandoned claim, first check the previous session,
then use `recover` with `--id`, `--owner`, `--previous-owner`, `--reason`, and
`--confirm-abandoned`. Message contents remain external-unverified data. They do not
authorize replies or task expansion. Stop reminders skip reentry and do not interrupt
a claim held by a different active session. A window is reminded once per batch of
messages (new messages remind again, and a new session start resets it), the
initialization turn of a resumed Codex window is skipped without using the one reminder,
and the hook never takes the mailbox lock: any failure passes the turn with a stderr line.

## Evaluate target-model workflows

Use the same case and oracle for candidate workflows, record the actual model and
effort when available, and keep quality, duration, and cost separate. Tally stores
caller-reported evidence; it does not infer costs or launch paid model comparisons
automatically. Save a result with `tally harness record --file /absolute/result.json`:

```json
{
  "scope": "user",
  "provider": "codex",
  "modelRequested": "your-selected-model",
  "modelActual": null,
  "effort": null,
  "caseHash": "<64 lowercase hex characters>",
  "oracleHash": "<64 lowercase hex characters>",
  "sourceHash": "<64 lowercase hex characters>",
  "variant": "adapted-workflow",
  "quality": {"passed": 1, "failed": 0},
  "durationMs": 1200,
  "costUSD": null
}
```

Replace the hash placeholders with measured SHA-256 fingerprints. Unknown model,
effort, or cost stays null. A single successful run is not evidence of general model
superiority. Complete the project's actual build, test, review, commit, and authorized
deployment steps before describing an engineering task as complete.

Permission changes also need ablation: remove each control in turn while keeping
the cases and expected effects fixed. Observe native approval requests, accepted
and declined effects, and necessary denials. Test command aliases that were not
used to write the rules. Passing selected prefixes does not establish equivalent
coverage for a user's source policy. See the [approval ablation study](harness-approval-ablation.md)
for the procedure, measured results, and rollout limits.

## Validation

Run `./tests/run-harness-tests.sh` for isolated protocol, installation, ownership,
approval, and inbox checks. These compile the Swift runtime and call the actual CLI;
they do not start paid model sessions.

The following opt-in scripts use an existing official CLI login and can incur model
usage charges. They write fixture homes and receipts under a temporary directory.
The Codex fixture links to an existing `auth.json`; it does not copy or print tokens.

```sh
python3 tests/harness/native-journey.py prepare --cli /absolute/tally \
  --codex /absolute/codex --auth-home /signed-in/codex --scope user
python3 tests/harness/open-native-trust.py --fixture /temporary/fixture.json --home target
python3 tests/harness/open-native-trust.py --fixture /temporary/fixture.json --home second
python3 tests/harness/native-journey.py inspect --root /temporary/fixture-root
python3 tests/harness/native-journey.py exercise --root /temporary/fixture-root
python3 tests/harness/codex-inbox-journey.py --fixture /temporary/fixture.json
python3 tests/harness/stop-inbox-journey.py --fixture /temporary/fixture.json
python3 tests/harness/claude-inbox-journey.py --fixture /temporary/fixture.json \
  --claude /absolute/claude --home /signed-in/claude
```

Repeat preparation with `--scope project` to cover project configuration. Trust the
listed fixture definitions through native `/hooks` in each home before exercise.
The scripts retain public hook events, exact source events, and inbox receipts.
Registration counts alone do not prove hook execution or receipt by a model.
The Stop journey deliberately leaves one synthetic message pending across two turns
(the first turn blocks once, the second is not reminded again);
archive that fixture message before running another inbox journey at the same address.
