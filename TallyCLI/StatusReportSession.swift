import Foundation

// The per-session block of `tally status --json`, split out of StatusReport.swift to keep that file
// under the length limit. Moved verbatim.
extension StatusReport {
    /// One running session: which account it is on, which project it is in, and how to reach it.
    ///
    /// WHAT THIS BLOCK IS FOR. Claude Code partitions the roster sessions publish about each other
    /// by config home (`$CLAUDE_CONFIG_DIR/sessions/`), so two sessions on two accounts are
    /// invisible to one another, while the sockets they listen on all sit in one machine-wide
    /// directory (MessagingSocket.swift). Tally supervises every account, so it can answer what
    /// neither session can ask: which conversations are open, where, and at which address. A caller
    /// looks its project up here and talks to the pid it finds.
    struct Session: Encodable {
        /// The account this session is running on right now, rewritten by a handoff. The join back
        /// to the `accounts` block above, which is where its quota lives. Absent only from a
        /// supervisor too old to have published one at its spawn AND whose conversation has not had
        /// a turn yet: an entry with no account is still a session that is running, and dropping it
        /// would be the roster losing the sessions that just started (SwitchRequest.swift).
        var accountID: String?
        /// The Claude Code process itself, not the Tally supervising it. Absent when it cannot be
        /// proved: the pid is published at spawn and read back only while that process is alive and
        /// still a child of that supervisor, so what is here is a running Claude Code rather than a
        /// number that was one (SwitchRequest.swift).
        var pid: Int?
        /// The Tally supervisor that owns this window: the address `tally session model --session`
        /// takes most directly. Present on every row of this Mac, absent on a row from another one.
        var supervisorPid: Int?
        /// The directory the session was launched in, fully resolved: the exact checkout, so two
        /// parallel lines of one repository are told apart (a worktree keeps its own inbox, and a
        /// message meant for the line is not a message for the trunk). Absent from a supervisor too
        /// old to have published one.
        var directory: String?
        /// The same session at repository grain: the MAIN repo's working tree, which every parallel
        /// line of it reports identically. In the currency `projectPolicy.path` is written in
        /// (ProjectPolicy.swift), on purpose, so the two blocks can be matched without a second
        /// notion of what a project is. Equal to `directory` when this checkout IS the main one, and
        /// for a directory that is not a repository at all.
        var project: String?
        /// The parallel line's own name (`tally worktree` lands them as `<repo>-<branch>`, and this
        /// is what is left after the repository's name is taken off), or absent when the session is
        /// on the trunk. Named by the one rule the pick panel names them by (`pickProject`).
        var worktree: String?
        /// The unix socket that Claude Code is listening on, published ONLY while a socket is really
        /// there (MessagingSocket.swift). Absent means "not addressable this way": the reader falls
        /// back to whatever file-level channel it has rather than dialling an address nothing is
        /// behind, which is what keeps this field honest across a Claude Code that changes where it
        /// listens.
        var messagingSocket: String?
        /// The conversation this session is addressed by, absent when it cannot be proved.
        /// Claude: the transcript UUID, paired with `messagingSocket` for `tally message claude
        /// --session`. Requires a socket and an account sidecar matching the context reading; an
        /// absent or unreadable sidecar cannot establish this pairing. The UUID must also match a
        /// transcript report stamped by the current live child.
        /// Codex: the thread id the child's own SessionStart hook recorded, paired with `home` for
        /// `tally message codex --home --thread`, and published only while the window can be messaged
        /// (`codex_route`: its hook bound its own thread; no terminal needed, CodexRoute.swift).
        /// This is a point-in-time address; the conversation can end or change after the report.
        var transcriptSessionID: String?
        /// The CODEX_HOME a Codex window runs on, as its supervisor recorded it at launch; present
        /// exactly when `transcriptSessionID` is, on a Codex row. Absent on every Claude row.
        var home: String?
        /// What this session is doing right now: `working`, `blocked` (Claude Code has asked for
        /// something and nobody has answered), `idle`, `sleeping` (idle-sleep reaped the child and the
        /// supervisor waits for Enter), or `unknown` (running, with nothing to say about it yet). Decided by the supervisor, which is the only process that can
        /// (SessionState.swift).
        ///
        /// ABSENT IS NOT `unknown`. The word means "this session cannot say", where absence means
        /// "this TALLY cannot say" - a supervisor from a build before the board shipped publishes
        /// nothing here while running perfectly well, and a reader that collapsed the two would
        /// report a whole class of live sessions as blank rather than as unanswered.
        var state: String?
        /// When it entered that state, so a reader can age the wait rather than the poll. Absent on
        /// the same terms as the word beside it, and always present when that word is.
        var stateSince: Date?
        /// When the idle-sleep path put this window to sleep, present exactly when `state` is
        /// `sleeping` (SessionInventory.swift). A sleeping row keeps its supervisor identity and
        /// carries no `pid`, `messagingSocket` or `transcriptSessionID`, because there is no Claude
        /// Code under it until somebody presses Enter in its pane.
        var sleepingSince: Date?
        /// When this supervisor last replaced its child (a handoff, reload, follow or self-update); absent when it
        /// never has, and from a supervisor older than the file that records it.
        var relaunchedAt: Date?
        /// WHY, IN THREE FIELDS, and they are here because `blocked` on its own was unanswerable
        /// from outside the process that decided it: six kinds of event produce that word, they are
        /// not alike (SessionState.swift's `UserWait`), and until 2026-08-15 telling them apart took
        /// a strings dump of Claude Code's binary rather than a command.
        ///
        /// What Claude Code said it wanted, in its own sentence, or what the transcript says the
        /// session is holding open. Present only while something is waiting.
        var reason: String?
        /// The `notification_type` of the event standing unanswered (`permission_prompt`,
        /// `idle_prompt`, …). Absent when none stands, when the event named no type, and from a
        /// supervisor too old to have recorded one - which is the same thing this whole block is
        /// under: absence means "this Tally cannot say".
        ///
        /// Published even where `state` is not `blocked`, deliberately: `working` beside
        /// `idle_prompt` says the hook fired and the session is not red because the conversation is
        /// not quiet, which is the whole judgement in one line.
        var noticeType: String?
        /// Whether the conversation was quiet on the tick that decided the state: the file silent,
        /// no tool call outstanding, no subagent writing. The other input to the same judgement,
        /// and the one that cannot be recovered afterwards.
        var quiet: Bool?
        /// What the window state judge (Rust, ClaudeWindowState.swift) made of a Claude window:
        /// `permission`, `question`, `loginFailed`, `runningWithBackground`, `running`, `idleReady` or
        /// `unknown`; whether background work is `present`, `absent` or `unknown`; and how many, only
        /// when the roster can stand behind a number. Absent on Codex rows and on a supervisor from
        /// before the judge.
        var card: String?
        var background: String?
        var backgroundCount: Int?
        /// A Codex launch stuck before its prompt: its name, rows, what `tally session skip-update` would choose (`answer`) and the id it needs.
        var startupScreen: CodexStartupScreenRecord?
        /// Capabilities of this resident, independent of whether a model supports these actions.
        var provider: String?
        var supportedActions: [String]?
        /// Whether the window runs inside tmux, from its launch record (`sessionInTmux`). Absent when
        /// the record cannot say (none, or one from before the pane field with no sign of tmux in it),
        /// which is not the same as false.
        var inTmux: Bool?
        /// Always true on a row of this Mac: the roster lists live supervisors only, so a window
        /// running outside Tally is not listed at all. Absent on a row from another machine.
        var supervised: Bool?
        /// The other host this read-only row runs on (no pid, no actions); absent means this Mac.
        var machine: String?
        /// The model serving this session: the one seen on its last turn, else the `--model` it was
        /// launched with; and the launch `--effort`. Absent when the supervisor has published neither.
        var model: String?
        var effort: String?
        /// The Claude Code task list this session writes (TaskListPin.swift); absent until pinned.
        var taskList: TaskList?
        /// The project settings file that gives this Claude session a status line of its own, so
        /// `tally statusline` never runs in it (ProjectStatusLine.swift). Absent when nothing
        /// overrides it, for a Codex session, and when the session published no directory.
        var statusLineOverride: String?
        /// This window's own short address (`t7`): the one name for it that survives a self-update,
        /// an account handoff and sleep, shared by Claude and Codex windows, and what `--target`
        /// takes on `tally type`, `tally message` and `tally send`. A closed window's address is not
        /// reused. Absent from a supervisor too old to publish one.
        var address: String?
        /// The ways a send can reach this window right now: `type` (its terminal) and
        /// `native_message` (its own transport). Empty for a sleeping window, absent when the row
        /// is not from this Mac.
        var sendCapabilities: [String]?
        /// Where this window's terminal is held: `tally_tmux` (a `--keep-running` window, which
        /// outlives the terminal showing it), `tty` (an ordinary terminal, which does not) or
        /// `unknown`. Absent when the row is not from this Mac. The socket and pids behind it stay in
        /// the supervisor's sidecar.
        var terminalHost: String?
        var capabilities: Capabilities?
        /// Where this row's `state` comes from and how far to trust it. Absent when the row is not
        /// from this Mac.
        var stateObservation: StateObservation?

        /// Whether this window's supervisor is on the installed build, replacing itself, or waiting
        /// for a restart of the window, and why.
        var update: Update?

        struct Update: Encodable {
            var state: String
            var running: String?
            var installed: String?
            var reason: String?
        }

        struct StateObservation: Encodable {
            /// `claude_native` or `codex_native` (the provider's own state record, written by the
            /// supervisor), or `none` when this window has no state record at all.
            var source: String
            /// When the source last saw the window. Absent while the state record carries no
            /// per-tick time (it is rewritten only when something changes).
            var observedAt: Date?
            /// The reading is missing, so `state` and `stateSince` say nothing.
            var stale: Bool
            /// The finer reason the state record already carries (`card`, else `noticeType`).
            var detailCode: String?
            /// Which evidence made the judge call this state, one fixed code per judge branch
            /// (`registry_permission_confirmed`, `transcript_question`, `rollout_open_turn`, `evidence_stale`, ...);
            /// `evidence_unavailable` when the record carries none (no record, or one from before the field).
            var reasonCode: String = "evidence_unavailable"
        }

        struct Capabilities: Encodable {
            /// `tally attach <address>` can reconnect to this window right now.
            var attach: Bool
            /// `tally read` and `tally wait-text` can look at its screen (history included): the
            /// same low-cost hint as `attach` for a Tally-owned tmux (a published host whose socket
            /// is there); the full check is made when the command runs.
            var readScreen: Bool
            var readHistory: Bool
            var waitText: Bool
            /// The host itself reports this window's agent state (herdr, once it is read). False
            /// everywhere until a host reader exists.
            var nativeState: Bool
            /// This window's state can be judged from its screen. False until that reader exists.
            var screenState: Bool

            enum CodingKeys: String, CodingKey {
                case attach
                case readScreen = "read_screen"
                case readHistory = "read_history"
                case waitText = "wait_text"
                case nativeState = "native_state"
                case screenState = "screen_state"
            }

            init(attach: Bool, readScreen: Bool? = nil, nativeState: Bool = false, screenState: Bool = false) {
                self.attach = attach
                self.readScreen = readScreen ?? attach
                readHistory = self.readScreen
                waitText = self.readScreen
                self.nativeState = nativeState
                self.screenState = screenState
            }
        }

        struct TaskList: Encodable {
            var id: String
            var dir: String
        }
    }
}

// In an extension so the memberwise initializer stays available.
extension StatusReport.Session.StateObservation {
    /// What a row says given whether its supervisor published a state record at all and which
    /// provider it runs; nothing is judged here.
    init(recorded: Bool, codex: Bool, detailCode: String?, reasonCode: String? = nil) {
        guard recorded else {
            self.init(source: "none", stale: true, detailCode: detailCode)
            return
        }
        self.init(source: codex ? "codex_native" : "claude_native", stale: false, detailCode: detailCode,
                  reasonCode: reasonCode ?? "evidence_unavailable")
    }
}
