import Foundation
#if canImport(TallyRustCore)
import TallyRustCore
#endif

/// `git worktree remove [--force] <path>` run in `mainRepo`, through the one Rust implementation
/// `tally reap` also uses (rust/crates/core/src/git.rs). The worktree test harness links the same
/// Rust core, so there is no second, Swift-side way to remove a worktree.
func worktreeRemoveGit(mainRepo: String, path: String, force: Bool) -> (out: String, err: String, code: Int32) {
    let r = gitWorktreeRemove(mainRepo: mainRepo, path: path, force: force)
    return (r.out, r.err, r.code)
}
