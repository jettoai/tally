import Foundation

// The help text of `tally session send` and `tally send`, split from SessionInputCommand.swift on file size.

/// What `--target` takes besides an address, told the same way by every verb that has the flag
/// (this file, SessionSendVerb.swift, MessageVerb.swift).
let targetNameUsage = """
A window NAME works there too: `<checkout>/<provider>` (`crm/claude`, the last component of the
launch directory, exactly and with its case), with `#<address>` added while two windows share it;
a name that matches two windows is refused with exit 8 and every candidate listed.
"""

let sessionSendUsage = """
usage: tally session send [<text>] [--session <pid> | --project <dir-or-name> [--provider claude|codex] | --target <address-or-name>] [--no-queue] [--composer-only] [--wait [--timeout <seconds>] [--result-text]] [--json]

Types <text> into a supervised session's own terminal and presses Return. Claude supports slash
commands and permission answers. With no text, Claude presses Return alone to answer the default
choice in a prompt. Typing and sending are one act: this exists to trigger what a session cannot trigger
for itself (`/clear`, `/compact`, an answer to a permission prompt), and a line left in the composer
triggers nothing. Run it inside the session it is meant for (an agent in that conversation can run it
as a tool call); --session names another one by either of its pids, the provider process that
`tally status --json` lists under `sessions[].pid` or the Tally supervising it.

--project <dir-or-name> names it by the directory it was launched in instead, matched against the same
`sessions[].directory` that JSON publishes: the exact checkout, so a parallel line of a repository
is addressed by its own path rather than by the trunk's. --provider claude|codex narrows that to
one kind of session. A directory that has more than one session is refused with the candidates
listed, naming the pid to pass to --session; a directory with none is refused too, and nothing is
queued either way. Whichever flag found the pid, everything after it is identical.

--project also takes a bare PROJECT NAME: a word with no slash, no `~` and no leading dot is
matched against the last component of every directory on the roster, exactly and with its case
(no prefix or fuzzy matching). Which reading applies is decided on the spelling alone and never on
what is on disk, so one command line means one thing wherever it is run. A name two different
directories answer to is refused with both full paths listed, and so is a name nothing was launched
under; pass a full path to name a checkout precisely.

--target <address> names one window by its own short address (`t7`), which `tally session list`
shows in its ADDR column (`windows[].address` with --json) for Claude and Codex windows alike. An address belongs to one window
and keeps it through a self-update, an account handoff and sleep; it is never given to another
window, so a script that read it can send to exactly that window. It is the way out of a --project
refusal that lists two windows. A sleeping window is refused with the usual line and nothing queued. A --target value that is
neither an address nor a name is refused with exit 2 and the reason; run `tally session list` to see
the available selectors.
\(targetNameUsage)
A line sent this way is pinned to the window it resolved to: if that window's process or conversation
changed before Return, the answer is `stale_target` (exit 4) and it is never re-resolved. Whether
anything was typed first is `transport.written` in --json: resend only when it is `nothing`.

A Codex window Tally just opened that nobody has typed in has no conversation yet, and takes ONE first
prompt through --target while `tally session list` shows `type_first_prompt` for it: one nonempty line,
no slash command, no --wait. It answers `Sent. Waiting for the first turn.` once the line was pasted and
Return pressed; it does not wait for the turn or read the window back. If the window changed in
between, the answer is `Pasted but not sent.` and the text stays in the composer as a draft.

--json prints one versioned document on stdout instead of the sentence: the target (address,
provider, binding), what the transport did (`transport.state`), whether there is evidence the window
took THIS line (`receipt.state`: `received` only for a Codex window whose own prompt was read back,
otherwise `unconfirmed`, or `none` when nothing was sent) and `completion`, which is
`not_requested` unless the send used --wait (below). A refusal carries `error.kind` (`not_found`, `ambiguous_target` with every
candidate and its address, `asleep`, `provider_mismatch`, `target_unavailable`, ...).

`tally send claude|codex [<text>] [--project <dir-or-name> | --session <pid> | --target <address-or-name>]` is the same send
spelled provider-first, and the one thing it adds: the session it reaches is checked against the
provider named, and one of the other kind is refused rather than typed into. This spelling stays,
and everything below is true of both.

Updated supervised Codex sessions support nonempty direct prompts when status lists `send`.
Codex requires trusted native lifecycle reporting and a completed turn before advertising this
capability. Monitoring-only sessions must restart with the current `tally codex`. Account, model and
reload controls remain Claude-only; status lists `clear` when the window can be reopened as a fresh one (the
project default provider when one is set, Codex otherwise; `tally session clear`). Use the native Codex UI for slash commands, shell mode and empty Return.
Codex waits while working, asking permission, unknown, or while a human is typing. Once quiet,
unexplained terminal input causes an explicit refusal because the composer may contain a draft;
submit an actual prompt in that session, wait for its turn to finish, then retry. Codex reports
sent only after a matching native prompt receipt; an unconfirmed terminal write must be inspected before retrying. Custom submit keys may
prevent confirmation. No frontmost-window or process-global keyboard fallback is used.

For Claude, text is typed when the session is waiting on you, idle, or done speaking, so a
request made mid-turn lands when that turn ends. Agents it dispatched do not hold it, whatever they
are doing: a `/clear` that lands while they are running ends them, and the log records how many.
Nothing is typed while the conversation itself is in a turn, while it is not reporting what it is
doing, while a restart of it is pending, or while somebody is typing in that terminal; a request
that never reaches a typeable moment within \(Int(sessionInputQueuedLife))s is refused and the
refusal names which of those stood in its way.

QUEUEING IS SUCCESS. Every caller waits \(Int(sessionInputGraceSeconds))s, which is long enough to
catch a session that is already idle, and then says the line is queued and exits 0. It does not wait
for delivery: a line behind a turn is doing what it was asked to, and a caller inside that session
that stayed would hold open the very turn it is waiting for. What became of it is recorded in
~/.tally/logs/input.log, including how many running subagents a `/clear` ended when it landed.

--no-queue is for a line meant for THIS moment, such as an answer to a prompt somebody is looking at:
if it is not typed within \(Int(sessionInputGraceSeconds))s it is withdrawn rather than queued, so it
can never land on a later prompt nobody has read. It exits \(sessionInputWithdrawnExitCode) when withdrawn.
--no-queue cannot be combined with --wait (a usage error, exit 2): a wait queues its line.

--composer-only is for a line meant for the composer and never for a dialog: if, at the moment it
would be typed, a permission request, a plan approval or an open question may be standing in front
of the composer (or Claude Code's session registry cannot be read to rule one out), nothing is
typed, not even Return, and the line is refused. It exits \(sessionInputComposerOnlyExitCode) when
refused that way within the wait; a queued line refused later is recorded in ~/.tally/logs/input.log
as `input=refused-dialog`; with --json that refusal's `error.kind` is `dialog_open`. A session whose
supervisor predates the flag is refused before anything is queued (exit 3); restart it once. Codex sessions never type into a permission wait, so there the
flag changes nothing.

--wait [--timeout <seconds>] (needs --target or --project, 1 to 900 seconds, default 180) holds the
command until the turn THIS line started has ended, and nothing is added to the typed text to tell
which turn that is: it is the ONE main-conversation prompt in the record, after the send, whose text
is exactly this line (a second one leaves the answer ambiguous), written within 3 seconds after the
supervisor's own Return, which its receipt records (the release row it went through, the Return
time, for Codex the native turn id). One deadline covers queueing, the receipt and the turn; a line
not typed by then is withdrawn. With --json the document keeps every field and adds to `completion`:
`state` is `completed` (exit 0), `interrupted` (exit 1), `failed` (exit 1), `unconfirmed` (nothing ties
the record to this line; exit 1) or `timed_out` (exit 124), `turnId` is the turn's id, and `reason`, `evidence`,
`cursor` and `elapsedMs` say why and from which records. A Claude window launched by the SDK entry,
a slash command and a task notification start no turn the record closes, so they end `timed_out`
(reasons `no_turn_duration`, `prompt_not_seen`), never `completed`. One --wait at a time per window
(the second is refused `target_busy`, exit 3), and not from inside the window being waited on.
A `timed_out` also carries `phase`: `queued` (the line never reached the window: safe to resend), `sent` (typed, the
record has not shown its prompt), `running` (the turn is open) or `blocked` with `blockedOn`
`permission` or `question` (the window's supervisor reports a confirmed dialog waiting for a person).
It is the last reading before the deadline, never inferred from silence; no reading means no `blocked`.
--result-text (only with --wait, else a usage error) adds `resultText` to a `completed` document: `text`, the
last text the judged turn wrote (the same turn the wait decided on, never the one before or after it),
cut to 4096 bytes on a character boundary with `truncated` saying so, and `source`, `claude_transcript`
or `codex_rollout`. No other state carries it; an empty `text` means the turn wrote no text.
`unconfirmed` (exit 1) MAY MEAN THE LINE WAS TYPED: do not send it again automatically; read the
reason (`no_wait_evidence` is a window whose supervisor predates this check or whose Return was not
observed) and the window first. Four cases `completed` cannot rule out, by what can be seen from the
record: a Claude main turn that has not reached the transcript yet; an unrecognised interleave of
somebody's typing on the shared Claude terminal; a submission of the same text from outside the
supervisor (another terminal or an IDE) in the same conversation; and a competing prompt written in
the same millisecond as the Return that lands after the last read.

For a hand-over clear, use `tally session clear`: same queueing, and it may reopen the session on a
healthier account instead of typing (nothing here decides anything about accounts).

One send at a time per session: a second one while the first is still queued is refused rather than
replacing it. At most \(sessionInputMaxBytes) bytes of UTF-8, for short direct input.

Exit codes: 0 confirmed or queued; 3 \(sendExitLegend(verb: .send)); 4 the target changed (stale_target: the window exited or was replaced, or its conversation changed; see transport.written in --json); 5 withdrawn untyped (--no-queue); 6 refused untyped because
a dialog may stand in front of the composer (--composer-only); 8 the directory or name matched more
than one window, so nothing was queued (pick one with --target); 1 something went wrong.
"""
