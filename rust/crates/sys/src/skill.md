tally --skill: how an agent works with the other windows Tally supervises. This text ships inside the CLI,
so it is the manual of the version you run. Flags, exit codes: `tally <verb> --help` (full usage for type, send, message).

FIND A WINDOW
  tally session list [--all] [--json]   every supervised window: name (<checkout>/<provider>), short
      address (t7), state and REACH, the selector that works now. --all also lists agents Tally does
      not supervise: listed, never sent to. `tally status --json` has sessions[].address too.
  --target takes an address (t7) on read, wait-text, interrupt and attach. The send verbs (session
  send, type, message claude) also take a name `<checkout>/<provider>`. A bare word such as baton is
  neither: exit 2 (a bare project name goes to --project). A name or project matching two windows is
  refused with both addresses (exit 8): pick one address, never guess.
  Use the selector REACH prints: for a window with ADDR `-` it is `--session <pid>`. REACH
  `restart it to make it addressable`, `asleep: ...` or `-` means nothing can be sent to it now.

SEND
  tally session send "<text>" --target <t>   types the line and presses Return; at most 200 UTF-8
      bytes. With no text a Claude window gets Return alone (it answers a prompt on its default).
  tally type <claude|codex> "<text>" ...     the same send; refused if the window is the other kind.
  tally message <claude|codex> "<text>" ...  hands text to the native transport: no key is pressed, so it
      cannot answer a dialog or run a slash command; up to 65536 bytes (--file <absolute-path> for long text).
      Both kinds take --target <name-or-address>; Codex also takes --home and --thread. A Codex window needs
      a conversation first; without one the refusal names why (no_thread_yet, root_rejected, binding_stale,
      child_gone, rollout_missing) and nothing is typed. Prefer it to `tally type` (one line, 200 bytes).
  To answer the prompt showing now use --no-queue: a line not typed at once is withdrawn (exit 5)
      instead of queued, so it cannot land on a later prompt. It cannot be combined with --wait.
  --json prints one versioned document: target, transport, receipt, completion, error.

WRITTEN IS NOT RECEIVED IS NOT DONE
  - transport.written says what the send left: nothing, partial, whole or unknown.
  - receipt.state is `received` only for a Codex window whose own prompt was read back. A Claude
    window stays `unconfirmed` even when its turn completes, and so does any native message.
  - To learn the work is done add --wait to session send or type (message has none). It needs
    --target or --project and holds until the turn this line started has ended.
    --timeout <seconds> (1 to 900, default 180) is valid only with --wait.
  - completion.state: `completed` is the only exit 0. `interrupted`, `failed` and `unconfirmed`
    exit 1 and `timed_out` exits 124. `unconfirmed` may mean the line was typed: do not resend
    automatically.
  - On timed_out, completion.phase says where it stood: queued (never reached the window, safe to
    resend), sent, running or blocked (completion.blockedOn is permission or question).
  - --result-text (only with --wait, read it with --json) puts the turn's last text in
    completion.resultText.text, only when completed, cut to 4096 bytes (resultText.truncated).
  - Exit 4 (stale_target) means the target changed. For send and type read transport.written in
    --json: resend only when it is `nothing`. For message, 4 means nothing was written.

LOOK, DO NOT TOUCH (read only)
  tally session list, tally status --json, tally events --since <n> | --follow | --latest-seq,
  tally inbox list --provider <p> --project <absolute-dir>, tally inbox status --provider <p>
  --project <absolute-dir> --id <id>, tally read --target <t>, tally wait-text --target <t> -- <text>.
  read and wait-text work only on a window whose capabilities.read_screen (in tally status --json) is
  true: one started with --keep-running, not one in an ordinary terminal, your own tmux or herdr.
  For the others `tally status --json` sessions[].state and card are the read-only view.

CHANGE STATE
  session send (also with no text), type, message, session clear (Codex too: use it or `ty clear`,
  never type /clear), session model, interrupt (presses Esc once), attach, reload, worktree remove,
  project set|clear, account, model, events --deliver-once, events sink set|clear,
  inbox post|claim|ack|release|recover.

HABITS
  - Run `tally session list` first, use the address it prints; never --wait from inside the window waited on.
