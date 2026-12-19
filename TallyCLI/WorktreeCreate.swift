import Foundation
#if canImport(TallyRustCore)
import TallyRustCore
#endif

// `tally worktree create <branch>` (Git only) and the parsing of `tally worktree open <branch>`
// (found and entered by `enterWorktree`, the same tail `tally claude -w` runs). Every question about
// git's worktree registry is answered by rust/crates/core/src/git/worktree_actions.rs; this file only
// words the answers.

/// The registry, main checkout first; nil when git could not say. The one reading every command uses.
func worktreeEntries(mainRepo: String) -> [WorktreeEntry]? {
    gitWorktreeEntries(mainRepo: mainRepo)?.map { WorktreeEntry(path: $0.path, branch: $0.branch) }
}

/// The linked worktrees that sit on a branch (what a menu offers), chosen by the Rust core.
func removableWorktrees(_ entries: [WorktreeEntry]) -> [WorktreeEntry] {
    gitWorktreeRemovable(entries: ffiEntries(entries)).map { WorktreeEntry(path: $0.path, branch: $0.branch) }
}

func ffiEntries(_ entries: [WorktreeEntry]) -> [FfiWorktreeEntry] {
    entries.map { FfiWorktreeEntry(path: $0.path, branch: $0.branch) }
}

/// The sentence for a refusal from the Rust core (`kind` is its refusal name).
func worktreeRefusalText(_ r: FfiWorktreeAction, branch: String) -> String {
    switch r.kind {
    case "registered":
        return "branch \(branch) already has a worktree at \(r.path); open it with: tally worktree open \(branch)"
    case "main_checkout": return "branch \(branch) is the main checkout, not a worktree"
    case "path_taken":
        return "\(r.path) is already the worktree of \(r.detail.isEmpty ? "another branch" : "branch " + r.detail) - pick another name"
    case "path_exists": return "\(r.path) already exists but is not a registered worktree - remove it or pick another name"
    case "moved": return "worktree \(branch) moved while it was being opened"
    case "not_found": return "no worktree for branch \(branch); create it with: tally worktree create \(branch)"
    case "dir_missing":
        return "the worktree for branch \(branch) is registered at \(r.path) but its directory is missing (git worktree prune clears the registration)"
    default: return r.detail
    }
}

let worktreeCreateOpenUsage = """
usage:
  tally worktree create <branch>  make ../<repo>-<branch> on <branch> (a new branch unless it exists)
                            and print its path; runs git only, opens nothing
  tally worktree open <branch>    open the existing worktree of <branch> in Claude (setup hook, shared
                            memory, then launch); never creates one
"""

/// `<branch>` of `create|open <branch>` (args are the words after the subcommand); anything else prints
/// the usage and exits 2.
func worktreeBranchArgument(_ args: [String]) -> String {
    guard args.count == 1, !args[0].hasPrefix("-") else { warn(worktreeCreateOpenUsage); exit(2) }
    return args[0]
}

/// stdout is exactly the new path; git's own output goes to stderr.
func runWorktreeCreate(args: [String]) -> Int32 {
    let branch = worktreeBranchArgument(args)
    guard let mainRepo = resolveMainRepo() else {
        warn("not inside a git repository")
        return 1
    }
    let made = gitWorktreeCreate(mainRepo: mainRepo, branch: branch)
    guard made.kind.isEmpty else {
        warn(worktreeRefusalText(made, branch: branch))
        return 1
    }
    if !made.detail.isEmpty { warn(made.detail) }
    print(made.path)
    return 0
}
