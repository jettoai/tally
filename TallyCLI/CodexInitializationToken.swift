/// The one word a resumed Codex session answers its initialization turn with. The supervisor
/// asks for it (CodexStartMode.swift) and the inbox Stop hook recognizes it (InboxCommand.swift),
/// so the two cannot drift apart.
let tallySessionReadyToken = "TALLY_SESSION_READY"
