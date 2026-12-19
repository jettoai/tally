import Foundation

// One section of the Claude Code skill, split from IntegrationsSkillContent.swift, which is
// within a few lines of the 500-line limit. Interpolated into skillMarkdown() there.
extension IntegrationsStore {
    nonisolated static let sessionsSkillSection = """
        # Who else is running, and how to reach them

        Before naming any other window, list them:

        ```
        tally session list          # every window Tally supervises, yours first
        tally session list --all    # plus the coding agents Tally does not supervise
        ```

        The MCP tool `sessions` returns the same document as `tally session list --json`. A new
        window is shown this list once at SessionStart; run the command again rather than trusting
        that copy, because windows open, close and sleep.

        Each row is NAME, ADDR (the short address), STATE, SEND (the ways in: `type`, `message`, or
        `-` for none) and REACH (the selector to send with). Your own row is marked `you`.

        - A name is `<checkout>/<provider>`: the last component of the directory the window was
          launched in, exactly and with its case, then `claude` or `codex` (`crm/claude`). While two
          windows share a name, each shows `#<address>` after it (`tally/claude#tc`). A shell reads
          `#`, so quote such a name (`--target 'tally/claude#tc'`) or copy REACH, which is quoted
          already.
        - Send with `--target <name-or-address>`. Either kind of window takes
          `tally message <claude|codex> "<text>" --target <name>`, a message into its own queue that
          touches no keyboard (up to 65536 bytes; for long text use `--file <absolute-path>`), and
          `tally type <claude|codex> "<text>" --target <name>`, which types and presses Return
          (ONE line of at most 200 bytes; a longer one is refused, so write long text to a file and
          send its path). Prefer `message` to hand another agent work or text, and `type` only to
          answer a prompt or run a keystroke command. A Codex window takes a message once it has
          answered at least once; its SEND shows `message` then. A Codex window whose SEND has no
          `message` has no conversation Tally can queue into yet: `tally message codex` says why
          (`no_thread_yet`, `root_rejected`, `binding_stale`, `child_gone` or `rollout_missing`),
          and nothing is typed in its place. To clear a window use `tally session clear` (the
          window you run in) or `ty clear <address>` (another one), for either kind; never type
          `/clear` into a Codex window: it is reopened as a fresh Codex window (same address, new
          conversation) once its turn ends, or as the project's default provider when one is set.
        - A name two windows answer to is refused with exit 8, listing every candidate with its
          address and state, a sleeping twin included: the bare name `kooai/claude` never picks the
          awake one for you. Send again with the full name `kooai/claude#<address>` or with
          `--target <address>`. A name changes when a twin opens or closes; the address belongs to
          one window for its whole life.
        - A `--target` value that is neither an address (`t7`) nor a name (`crm/claude`) is refused
          with exit 2 and says so (`error.kind` is `usage` under `--json`). A well-formed address
          nobody holds is refused with exit 3 (`not_found`). `tally message claude` aimed at a
          Codex window is refused with exit 3 (`provider_mismatch`) and points at `tally message
          codex`.
        - SEND is what a window accepts; REACH is whether it can be named right now. A row with
          SEND `type` but REACH `restart it to make it addressable` or `asleep: press Enter in it
          to resume` cannot be sent to by any selector: a name, an address and `--session <pid>`
          all go through one resolver, and it refuses that window the same way each time. The only
          `--session` form that works is one REACH itself prints (`--session 123`, for a window
          with no address). Do not look up a pid and retry; relay what REACH says. A `-` in REACH
          means the same: there is nothing to send with.
        - `restart it to make it addressable` means the window's supervisor does not publish
          what an addressed send needs (an older Tally build). Only a person can fix it: close the window and open it
          again in the same directory with `tally claude --resume <id>` or `tally codex resume
          <id>`, where `<id>` is that window's `transcriptSessionID` in `tally status --json`.
          The reopened window is a new window with a new address.
        - `see note N` in REACH points at note N under the table, the reason in the send path's own
          words. Relay it. Its closing `Nothing was queued.` describes the list: listing sent
          nothing. It does not report a send that just failed.
        - A row marked `you` is the window you run in. `tally message claude --target <your own
          name>` writes into your own conversation: it arrives as a user message once this turn
          ends. If the window the user named resolves to your own row, confirm with them first.
        - Check before sending: `tally message claude "<text>" --target <name> --dry-run` writes
          nothing and prints one JSON object. It reports `label`, `address` and `isSelf` with the
          values `tally session list --json` gives that window in `windows[]` (`isSelf: true` means
          the window is your own: confirm with the user before sending). With `--json`, read them
          under `target`. Its `socket` field, `/tmp/cc-socks/<pid>.sock` (JSON escapes the slashes
          as `\\/`), has the `pid` of that window in `tally session list --json` (not
          `supervisorPid`). `"received": false` and `"state": "dry-run"` are the normal values of a
          dry run, not a failure. `tally type` has no dry run.
        - `tally type` is `tally session send` spelled provider-first: its exit codes are the
          `tally session send` table below, and `--wait` adds exit 124 when its deadline passes.
        - `tally message` has its own exit codes: 0 written or queued, 2 usage or a message the
          transport refused, 3 no session was addressed, 4 the window changed after it was
          resolved (a new process, or a `/clear`), so nothing was sent, 8 a name matched more than
          one window, 1 the transport failed. The 200-byte limit and the exit table for `tally session send`
          below are not its rules; a message may be up to 65536 bytes.
        - The agents `--all` adds are for reading only: Tally does not hold their terminal and no
          supervisor sits in front of them, so nothing can be sent to them. Names listed under
          `--all` take no part in `--target`: if one shares a name with a Tally window, `--target`
          finds the Tally window only and never answers exit 8 because of it. What to do about one
          depends on its `external[]` fields:
          `kind` is `interactive` (a terminal UI), `headless` (no terminal, such as `claude -p`),
          `service` (a provider's background service, such as Codex's app-server) or `desktop_app`
          (an agent embedded in an app such as ChatGPT). `launcher` is who started it:
          `inside_tally_window` (a command run inside a Tally window, which `parent` names by
          address) or `external` (anything else; Tally's own are not listed). A `headless`, `service` or
          `desktop_app` agent has no conversation to join: read only. An `inside_tally_window`
          agent is part of its parent window's work: send to `parent` instead, and do not end
          it. Only an `interactive` agent with launcher `external` can be brought under Tally: end
          it and start it again with `tally claude` or `tally codex`, which opens a new conversation.
        - `tally session list --json` and the MCP tool `sessions` carry the same facts in
          `windows[]`: `sendVia` is SEND (its values are `type` and `native_message`, the latter
          shown as `message` in the table), `reach` is REACH (null for every case that is not a
          selector), `refusal` is the note's reason, `isSelf` marks `you`. The JSON has no field
          for `restart it to make it addressable`: such a window shows a non-empty `sendVia` and
          `reach: null` with `refusal: null` (its `address` may be set or null, so it does not tell
          this case); an asleep one shows `state: "sleeping"`. Read the text table for the wording.
          With `--all` (`{"all": true}`
          for the tool) `external[]` lists the other agents; their `sendRefusal` is
          `not_tally_held`.
        """
}
