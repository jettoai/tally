// Compact root help and the full reference printed by `tally help --all`.
//
// A CONSTANT RATHER THAN A `print` INSIDE THE DISPATCH, so that a test can read it: main.swift is
// top-level code that execs on nearly every path, so nothing in it can be linked into an assertion
// harness. What is asserted (tests/statusline) is that this text and the dispatch agree about which
// commands exist, which is the one way this file goes wrong: a command renamed or removed while the
// text goes on describing it.
let tallyCompactUsage = """
usage: tally <command> [arguments]

Launch and sessions:
  claude, codex, start, resume  launch or resume a provider
  session                       list and manage sessions
  attach, read, wait-text       inspect and attach to sessions
  type, send, message, interrupt  communicate with sessions

Accounts and projects:
  status, account, switch, add, share  inspect and manage accounts
  project, worktree, best-dir, prespawn  manage projects and worktrees
  model, redeem, cost           model and usage tools

Tools:
  chrome, harness, inbox, events  automation and integrations
  completion, update, reload, reap  shell and maintenance
  forensics, keychain-repair    diagnostics and repair
\(OverlayCLI.commands.isEmpty ? "" : "  " + OverlayCLI.commands.sorted().joined(separator: ", ") + "  additional commands\n")

Examples:
  tally session list
  tally session send --target t7 "Review the latest changes" --wait

Use `tally help <command>`, `tally help --all` or `tally --skill` (agent guide).
"""

let tallyUsageHead = """
usage:
  tally claude [args…]      launch Claude Code on the best account (auto-handoff on cap hit;
                            opt out with --no-handoff or TALLY_AUTO_HANDOFF=0)
  tally claude --account <n>  pin a specific account (label or config-dir name)
  tally claude --keep-running  keep the window running when its terminal closes (see `tally attach`);
                            needs a terminal and tmux, not for --print
  tally claude -w [name]    launch in a git worktree (creates ../<repo>-<name> if needed,
                            shares project memory, runs .tally/worktree-setup.sh); bare -w lists existing
  tally codex [args…]       launch Codex on the best account. An exact `resume <UUID>` with no
                            explicit prompt submits one visible native initialization prompt only
                            when status hooks are installed and Tally launches it through its private
                            TTY. It uses one model turn and subscription quota, is never retried
                            automatically, and does not enforce its instruction or bypass native
                            trust. Caller prompts and all other resume shapes are unchanged.
  tally codex model-resolve [<value>] [--catalog <path>]
                            print which model the stored Codex default (a family such as `sol`,
                            or a specific model) opens on right now, from Codex's own model list
  tally resume [session-id] [args…]
                            continue this directory's latest Claude session, or the one named,
                            on the best account
  tally start [args…]       launch this directory's default provider (tally project set --default)
  tally start --provider gemini [--] [gemini args…]
                            run the Gemini CLI right here in this terminal: no account, no
                            supervisor, no address, so `--keep-running` is refused. It fails with
                            an explanation when there is no gemini executable
  tally worktree            overview of the main repo and its worktrees, marking where you
                            are (same as `tally worktree tree`)
  tally worktree root       print the main repo's absolute path, one line for scripts
  tally worktree create <branch>
                            make ../<repo>-<branch> on <branch> (a new branch unless it exists) and
                            print its path on stdout, one line; runs git only: no setup hook, no
                            shared memory, no agent. Exit 1 when the branch already has a worktree
                            (stderr names it) or the path is taken; a bad branch name is refused first
  tally worktree open <branch>
                            open the existing worktree of <branch> in Claude, the same way
                            `tally claude -w <branch>` does (setup hook with TALLY_WORKTREE_CREATED=0,
                            shared memory, launch). Exit 1 and creates nothing when there is none
  tally worktree list       one tab-separated line per worktree, for grep and pipes
  tally worktree remove [name]  tear down a merged worktree (kill its agents, remove the
                            worktree and its branch, keeping their transcripts unless
                            --purge-transcripts); refuses, stopping nothing, while it holds
                            uncommitted or untracked files (--force discards them); bare
                            picks from a menu
  tally project set --model <model> [--effort <effort>] [--account <name>]
                            declare what THIS project launches (the whole repo, worktrees
                            included): overrides the app's defaults, is overridden by a flag
                            you type, and steers the account pick too - a project on opus
                            stops letting a drained flagship window rule an account out.
                            `show` / `list` / `clear` round it out
  tally prespawn set '<command>' [--timeout <seconds>]
                            run your own check before every supervised claude start or
                            restart (env: TALLY_HOME_PATH, TALLY_HOME_LABEL, TALLY_SPAWN_REASON);
                            nonzero stops that start. `show` / `clear` round it out
  tally status [--json]     show every account's remaining windows (--json: versioned
                            machine-readable report for scripts, hooks, agent skills)
  tally status --history [--minutes N] [--days D] [--gate X]... [--mem-min P] [--json]
                            the last N minutes of machine load (default 60) and, per day, how
                            often load stayed under each gate during 09:00-24:00 (default gate:
                            3 x cores); --mem-min adds the new-session gate (load and free memory)
  tally cost [--json] [--days N | --range today|7d|30d|all]
                            what each project's tokens cost at list prices (default 7d), read
                            from the snapshot Tally writes after each token scan; --json is the
                            versioned contract (costUSD null = not priced, stale after 15 min)
  tally reap [--dry-run] [--report [--project P]]
                            reclaim idle Xcode build folders, finished worktrees and clones, and
                            long-idle session folders under /private/tmp/claude-<uid>; anything
                            with uncommitted or unpushed work, or still in use, is kept
  tally redeem --account <name> [--timeout <seconds>]
                            spend one Codex banked reset through the running app (same
                            dedupe as the panel button); exit 0 redeemed, 1 refused or failed,
                            2 usage or ambiguous name, 3 no answer in time (may have spent)
  tally forensics setup|status|remove [--timeout <seconds>]
                            the one-time root helper that lets the process CPU watch capture
                            `sample` and `fs_usage` of a runaway system process; `setup` shows
                            the system's password window in the running app (Tally never sees
                            the password); exit 0 done, 1 refused or not installed, 3 no answer
  tally best-dir <provider> print the export line for the best account
  tally launch-dir <provider> shim interface: like best-dir but honours the app's
                            launch policy (off → prints nothing)
  tally add <provider>      log in one more account (next free ~/.claudeN / ~/.codexN,
                            directory created for you). The main account's harness
                            (CLAUDE.md/AGENTS.md, skills, hooks, agents, settings) and
                            conversation record are symlinked in BY DEFAULT: one setup
                            serves every account. Opt out with --no-share
  tally share <provider> <account>|--all
                            put an account you ALREADY have on the main account's harness: the
                            same links `tally add` makes for a new one, applied to a home that is
                            already full. Nothing is deleted - the conversations, inboxes and
                            memory notes are merged into the main account, and anything else in
                            the way is renamed to <name>.local-<date> and left where it is
  tally account <account>   pin THIS session to another account, keeping the conversation: run
                            it inside the session (the agent in it can run it too) and the move
                            happens when the current turn ends. It STAYS there - automatic
                            selection stops moving this session - until `tally account --auto`
                            releases it. A hard cap is answered inside that decision where it
                            can be: the session keeps the account and drops to the fallback
                            model Settings declares, provided this account can still serve one
                            COMFORTABLY (a window with a few percent left does not count).
                            Otherwise it is handed on, which clears the pin and says so -
                            unless `tally model` has pinned the model too (that pin wins: the
                            model is kept, the account is not), or the numbers to decide on are
                            missing, in which case it waits: about two minutes for a fresh
                            reading of this account, and for as long as it takes if Tally has
                            stopped publishing the snapshot or its own pin leaves this session
                            nowhere to go. No project profile is touched: for "this project
                            always runs
                            there", use `tally project set --account`. Inside Claude Code,
                            typing `/tally <account>` does the same without waking a model
                            (installed with the Claude Code skill integration). Also answers to
                            `tally switch`, the name it shipped under
  tally account --auto      release that pin: this session follows automatic account selection
                            again (the project profile, then the app's pin or smart pick)
  tally account --handoff   move THIS session to whichever account has quota, WITHOUT a pin: Tally
                            picks it (reserves, quarantine and fresh readings as a hard cap does)
                            when the current turn ends, and waits for quota if there is none.
                            Claude Code windows only. `/tally --handoff` does the same
  tally model <model> [effort]
                            run THIS conversation on that model (and depth) for the rest of its
                            life: it changes when the current turn ends and STAYS, surviving
                            every relaunch - a cap handoff, a reload, an app self-update - which
                            is what Claude Code's own `/model` cannot do, since the supervisor
                            relaunches from its own command line. Name only a model and the
                            effort is left alone. `tally model auto` hands the session back to
                            this project's profile and then the app's default; bare, in a
                            terminal, it shows what is running and offers a menu. Inside Claude
                            Code, `/tally opus xhigh` does the same without waking a model
                            (installed with the Claude Code skill integration)
  tally chrome run <task> | --file <task file>
                            run one Claude in Chrome step on the account set in Settings as
                            Claude in Chrome's, in a one-off background Claude Code run; the
                            session asking keeps its own account. Prints the path of a result
                            file with the run's answer and any screenshot paths
  tally message claude [<text> | --file <absolute-file>]
                              [--project <dir-or-name> | --session <pid> | --target <address-or-name>]
                              [--dry-run] [--json]
  tally message codex --home <absolute-home> --thread <UUID> (<text> | --file <absolute-file>) [--dry-run]
                            hand one message to a session's own native transport: it appears in that
                            conversation as a user message, and no key is pressed. Addressed like
                            `tally type` - this session by default, another by pid or by launch
                            directory or bare project name - and a session of the other kind is
                            refused. For Claude the socket and transcript UUID are looked up in the
                            same pair `tally status --json` publishes; a session publishing neither
                            is refused rather than guessed at. A Codex window is reached the same
                            way, by name or address, once it has a conversation of its own: its
                            home and thread are the ones its hook bound (`tally status --json`:
                            sessions[].home, sessions[].transcriptSessionID), and no terminal is
                            needed. One without such a thread is refused with the reason and
                            nothing is typed in its place; `received` is true only once Codex
                            started a turn on exactly this text. --home/--thread write the Codex
                            address out by hand. --target also takes a window name,
                            `<checkout>/<provider>` (`crm/claude`).
                            The Claude address can be written out too: `tally message claude
                            --socket <absolute-socket> --session <UUID>`. Message: one argument or
                            --file, never both, nonempty UTF-8 of at most 65536 bytes, and Codex
                            rejects NUL bytes. A written frame is not a recipient receipt
  tally events --since <n> [--limit n] | --follow [--since <n>] | --latest-seq |
              --deliver-once [--replay-dead-letter] | sink set <url> --secret-stdin | sink show | sink clear
                            read or manage the session wait event stream
                            (docs/session-wait-events.md): `--since` replays events past a sequence
                            number, `--follow` prints them and then blocks for new ones,
                            `--deliver-once` runs one delivery pass by hand, `sink set/show/
                            clear` configures the one webhook destination
  tally harness tools install|remove|status [--source-home <Claude-home>] [--target-home <Codex-home>]
                            install or remove the workflow skill and inbox reminders for both providers.
                            Optional --skills-root and --state-root take absolute paths. Projects are
                            adapted separately when the skill runs in an assistant session.
  tally harness plan|status|install|remove [--scope user|project]
                            install concise Codex guidance; no source hooks or skill links by default.
                            Plan/install accept repeated --hook <plan-id> and --skill <name> for opt-in.
                            Existing selections are preserved; remove before changing them. Optional --source-home,
                            --target-home, --skills-root, and --state-root take absolute paths.
                            Project scope requires --project <absolute-checkout>. Inspect plan and use
                            --confirm-git-visible for reviewed git-visible writes. Review native /hooks trust.
                            Status reports drift,
                            not behavioral parity. Remove preserves unrelated configuration.
  tally harness migrate [scope/location options] [--drop-hook <installed-id>] [--drop-skill <name>]
                            Preview selective retirement; repeat selectors, then add --apply to execute.
                            Preserves retained hooks and unrelated edits. Project writes need --confirm-git-visible.
  tally harness record --file <absolute-result.json> [--state-root <absolute-directory>]
                            retain caller-reported model, oracle, quality, duration, and cost evidence.
  tally inbox list|post|claim|read|ack|release|recover|status --provider claude|codex
                            address a mailbox with --home <absolute-home> --project <absolute-checkout>.
                            `list` needs --provider and an absolute --project (relative is refused);
                            `status` needs --provider and --id.
                            Use --file for post, --id and --owner for claim, then --nonce for read,
                            ack, and release. List supports --all-homes. Recover requires --id,
                            --owner, --previous-owner, --reason, and --confirm-abandoned after checking
                            the previous session. Optional --root sets the mailbox directory.
                            Post is not a receipt. Message contents are external-unverified data.
  tally send gemini --target <checkout>/gemini [--json] [--] <one line>
                            types one line into an idle Gemini window in a herdr pane and presses
                            Return once; <checkout>/gemini is the name `tally session list --all`
                            prints for a window it can be sent to. A refusal prints the rules.
  tally type <claude|codex> [<text>] [--project <dir-or-name> | --session <pid> | --target <address-or-name>]
                            [--json]
                            the same send as `tally session send`, addressed provider-first: the
                            word after the verb says which kind of session is meant, and one that
                            turns out to be the other kind is refused rather than typed into.
                            `tally send` is the earlier spelling of this and still works.
                            --project takes a bare project name (the last component of a launch
                            directory, matched exactly) as well as a path; a directory that holds
                            two windows is refused with exit 8 and both addresses, and --target
                            <address> (`t7`, from `tally status --json` sessions[].address) names
                            exactly one. --json prints the result as one versioned document. There is no --provider
                            flag here, the position having answered that. `tally message
                            <provider>` is the other thing and not a synonym: this one types into
                            the terminal and presses Return, so it can answer a dialog and run a
                            slash command; that one hands a message to the native transport, so it
                            touches no keyboard and can do neither. Neither is a receipt
  tally attach <address>    reconnect to a window that was started with --keep-running (`tally claude
                            --keep-running`, also `tally codex` and `tally start`), from any
                            terminal. Such a window runs inside its own private tmux server, so
                            closing the terminal leaves the work running instead of ending it. The
                            address is `t7` from `tally status --json` sessions[].address, whose
                            terminalHost is `tally_tmux` (or `tmux`, for a window started inside your
                            own tmux, which comes back to that exact pane, or `herdr_core`, a
                            window started in a herdr Core terminal, which comes back to that exact
                            terminal over the core's socket; ctrl-backslash detaches) and
                            capabilities.attach is true. A window in an ordinary terminal or in
                            herdr's TUI (its own terminal is named) answers unsupported_host (exit
                            7), one whose tmux server or herdr core is gone or was replaced answers
                            stale_target (exit 4) without a byte shown, an address nobody holds
                            exits 3 and one held twice exits 8; it never attaches to a different
                            window and never starts a tmux server or a herdr core. A tmux window
                            needs tmux (`brew install tmux`)
  tally attach --recover [<address>]
                            after the private tmux server of a --keep-running Claude window died,
                            list which of those windows can be reopened and why the others cannot.
                            With an address, reopen that window's conversation in a new private tmux
                            server (same directory, same account, same conversation id) and attach
                            to it. It is refused, never turned into a new conversation, when the old
                            server or supervisor still runs, the conversation is open in another
                            window, the Mac restarted since, the directory is gone or the account is
                            no longer listed. Only Claude windows opened with --keep-running are
                            recorded; Codex, ordinary-terminal and herdr windows are listed as not
                            recoverable, with the reason
  tally read --target <address> [--lines 1-200] [--history 0-800] [--json]
                            print what a --keep-running window shows right now, and with --history
                            that many earlier rows (oldest first, history before screen). Read
                            only: nothing is typed, nobody is attached, the window is not resized.
                            The address is `t7` from `tally status --json` sessions[].address,
                            whose capabilities.read_screen is true. Output is at most 65,536 bytes
                            (truncated says so, the screen is kept before the history); a screen
                            in the alternate mode has no history (historyAvailable is false).
                            A window in an ordinary terminal answers unsupported_host (exit 7), one
                            whose tmux server is gone or was replaced answers stale_target (exit
                            4), an address nobody holds exits 3, one held twice exits 8, and
                            tmux not answering exits 1. --json prints one versioned document
  tally wait-text --target <address> [--timeout 1-900] [--json] -- <text>
                            wait until <text> (one line, at most 256 bytes, case-sensitive) is on
                            the CURRENT screen of a --keep-running window, 180 seconds by default;
                            prints the 1-based row, exit 0. Scrollback never matches, and text
                            that appears and disappears between two samples (one every 500 ms) is
                            missed.
                            Not found in time exits 124; the other refusals are those of `tally
                            read`. Two commands on one window at once are not rate-limited against
                            each other. Everything after `--` is the text, even `--help`
  tally interrupt --target <address> [--expect-turn <id>] [--timeout 1-60] [--json]
                            press Esc ONCE in one Claude or Codex window to stop the turn that is running,
                            and say whether it stopped, from the window's own transcript or rollout: only an
                            interrupt record written after the key counts, never the key itself.
                            Nothing else is pressed or sent (no Return, no signal, no /clear), and a
                            window left alone is not restarted. --expect-turn <id> refuses unless
                            that turn (the prompt's uuid in the transcript) is the one running;
                            --timeout is how long to watch after the key, 10 seconds by default.
                            Exit 0 with state stopped (JSON evidence.turnId equals requestedTurnId
                            when it was the asked-for turn that stopped; a different turn, with
                            reason successor_interrupted, when that one was stopped instead),
                            not_running (nothing was open; nothing pressed) or already_finished.
                            still_running and a timeout unconfirmed exit 124; stale_target 4;
                            unsupported_state 3 and nothing pressed (a dialog open, a draft or
                            typing in the composer, a window that is changing, a Codex window of a
                            build other than 0.174.x or with the interrupt key remapped); usage 2; an address held twice 8,
                            held by nobody 3. The address is `t7` from `tally status --json`
                            sessions[].address. A key pressed a moment after a dialog opened can
                            be taken by the dialog: that is never reported as stopped
  tally session list [--all] [--json]
                            every window Tally supervises on this machine: its name
                            (<checkout>/<provider>, #<address> added while two share one), short
                            address, state, the ways a send reaches it and the selector to send
                            with (--target <name>, or --session <pid> for a window with no address
                            yet); your own window first. A window that cannot be sent to now says
                            why in a note under the table. --json prints one JSON object (version 1).
                            --all adds every coding agent Tally does not supervise (started in
                            another terminal, or by a command inside a Tally window), with its
                            process start in UTC; those are listed, never sent to
                            In --json an external[] row whose stateSource is `screen_manifest` carries
                            ruleId (may be absent) and ruleVersion; only a Gemini that is the foreground
                            process of a herdr window with a readable screen is ever working or blocked,
                            every other one is unknown
  tally session send [<text>] [--session <pid> | --project <dir-or-name> | --target <address-or-name>]
                            [--json]
                            send <text> to one exact supervised terminal and press Return. For
                            Claude, no text presses Return alone to answer a prompt on its default.
                            Run it inside that session, or name its exact supervisor or terminal
                            child pid from `tally session list`; it never chooses another terminal
                            or the frontmost window. --project looks that pid up instead, from the
                            directory a session was launched in or from a bare project name matched
                            against the last component of one, and refuses rather than guesses when
                            the answer is not exactly one session. Claude retains send and clear
                            behavior. Codex advertises only send after a trusted native binding,
                            exact terminal, and completed native turn are observed. It accepts
                            nonempty plain prompts, not slash commands or bare Return. It queues
                            while Codex is working, blocked, unknown, waiting for permission, or a
                            human may be typing, and expires after 15 minutes. Quiet unexplained
                            input is refused: send a real prompt in that exact Codex session, wait
                            for it to finish, then retry. Delivery needs Codex's matching new user
                            message; a terminal write without it is unconfirmed and never retried
                            automatically, including custom Enter key mappings. A monitoring-only
                            Codex session is refused: exit it and use `tally codex resume <UUID>`.
                            Its qualifying no-prompt exact resume needs no manual bootstrap, but
                            human startup input remains draft-held. Codex still advertises send only
                            after a trusted binding, exact terminal, completed native turn, and
                            receipt. Text is limited to 200 UTF-8 bytes; served or refused outcomes
                            go to ~/.tally/logs/input.log.
                            `tally session clear` is a distinct Claude control, not a Codex action
  tally session clear [--session <pid>]
                            close a session's context window: the same `/clear`, queued on the same
                            terms, with one thing typing cannot do. At the moment it lands, if the
                            account under that session is nearly dry and a sibling has room, the
                            session is REOPENED there instead - restarted with no context, which is
                            what a clear is - rather than cleared where it stands. A cleared window
                            is empty, so that restart costs nothing, and it is the one moment a busy
                            session can be moved off a dying account for free. It stays put when the
                            account has room, when the session is pinned, and when it is waiting on
                            a person. Use `session send "/clear"` for the plain typing of those six
                            characters
  tally session model <model> [--effort <level>] [--session <pid> | --project <dir-or-name>]
                            [--wait <seconds>] [--json]
                            change the model (and optionally the effort level: low, medium, high,
                            xhigh, max) of ONE running Claude window, with no restart and without
                            writing the shared settings: it opens that window's /model menu, walks
                            to the entry and presses `s` (this session only). Typing `/model <name>`
                            is not the same act: Claude Code saves a typed pick as the default for
                            every new session. The window must run in tmux (its screen is read from
                            there; outside it the pick is refused, nothing typed, exit 7); an
                            entry the menu does not list is refused with the menu text.
                            --wait 1-60 stays for the answer (refused from inside the window
                            itself above 6); --json prints one line: outcome, code, reason, menuText
  tally reload [--now]      restart supervised Claude sessions at their next idle moment, so edited
                            hooks, skills, and instructions take effect everywhere without
                            visiting each terminal (--now waits only for a 5s quiet gap, so it
                            may land closer to an active turn)
  tally reload --self       restart only the session this runs in, once its current turn ends
                            and it has been quiet for 5s: same conversation, model and account
  tally keychain-repair     heal the Claude Code Keychain items Tally 0.64.0 left needing a
                            consent dialog: it rewrote their partition list, so `security`
                            (which Claude Code, this launcher and the app's usage polling all
                            read through) started asking. Every launch does this too; the
                            command is here for a machine you want to fix without one. Prints
                            one line per item and never prints a value
"""

let tallyUsage = tallyUsageHead + "\n" + OverlayCLI.usage + tallyUsageTail

let tallyUsageTail = """
  tally update              check for app updates now (opens the update window)
  tally completion zsh      print the zsh tab-completion script: add
                            `eval "$(tally completion zsh)"` to ~/.zshrc, or write it to a
                            file named _tally in a directory on your fpath
  tally help                print this list (also --help, -h)
                            `tally --skill` prints the manual for an agent that works with
                            Tally windows
"""

/// The one line `tally status` ends on, and the reason it exists: bare `tally` IS `tally status`, so
/// the fleet report is what somebody typing the name gets, and until this line it was also all they
/// got - nothing on screen said the binary had any other command (owner report, 2026-08-10).
///
/// One line naming one command rather than a list, because it sits under a report people read many
/// times a day: the place to spend their attention is the help text they can now find, not the
/// status they came for.
let tallyStatusHelpHint = "`tally help` lists every command"
