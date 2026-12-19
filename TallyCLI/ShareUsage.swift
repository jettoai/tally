import Foundation

// Split out of ShareCommand.swift so the help table can name it without compiling the whole command.

let shareUsage = """
usage: tally share <\(providers.map(\.id).joined(separator: "|"))> <account>
       tally share <\(providers.map(\.id).joined(separator: "|"))> --all

<account> is a label or a config-dir name, as `tally status` lists them. The main account's
harness (instructions, skills, hooks, agents, settings) and its conversation record are linked
into that account, so one setup serves the fleet and a conversation continues on any of them.
NOTHING IS DELETED: an accumulating directory (the conversations, the inboxes, the memory notes)
is merged into the main account file by file, and anything else already in the way is renamed to
<name>.local-<date> and left where it is.
"""

