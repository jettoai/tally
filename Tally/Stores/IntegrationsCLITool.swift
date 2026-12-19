import Foundation
import CryptoKit
import Darwin

extension IntegrationsStore {
    enum TyShortcutStatus: Equatable {
        case absent, managed, legacy, conflict
    }

    struct TyShortcutError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    nonisolated static var tyShortcutURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/ty")
    }

    nonisolated static var bundledTyURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ty")
    }

    nonisolated static var legacyTyBinaryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/tally/ty-cli/ty")
    }

    nonisolated static func tyShortcutStatus(at link: URL = tyShortcutURL, target: URL = bundledTyURL,
                                 legacyBinary: URL = legacyTyBinaryURL) -> TyShortcutStatus {
        let fm = FileManager.default
        if let destination = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            if destination == target.path { return .managed }
            if destination == legacyBinary.path {
                let store = legacyBinary.deletingLastPathComponent()
                let receipt = store.appendingPathComponent("sha256")
                // Match the opt-in installer's receipt without following replaced store files.
                if (try? fm.destinationOfSymbolicLink(atPath: store.path)) == nil,
                   (try? fm.destinationOfSymbolicLink(atPath: legacyBinary.path)) == nil,
                   (try? fm.destinationOfSymbolicLink(atPath: receipt.path)) == nil,
                   let file = try? legacyBinary.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   file.isRegularFile == true, (file.fileSize ?? Int.max) <= 128 * 1024 * 1024,
                   let proof = try? receipt.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   proof.isRegularFile == true, (proof.fileSize ?? Int.max) <= 256,
                   let data = try? Data(contentsOf: legacyBinary),
                   let expected = try? String(contentsOf: receipt, encoding: .utf8) {
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    if digest == expected.trimmingCharacters(in: .whitespacesAndNewlines) { return .legacy }
                }
            }
            return .conflict
        }
        return fm.fileExists(atPath: link.path) ? .conflict : .absent
    }

    /// Resolve by order without ever starting an unrelated command named ty.
    nonisolated static func firstTyCommand(in directories: [String]) -> URL? {
        for directory in directories where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent("ty")
            if FileManager.default.isExecutableFile(atPath: candidate.path),
               (try? candidate.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                return candidate.standardizedFileURL
            }
        }
        return nil
    }

    nonisolated static func installTyShortcut(at link: URL = tyShortcutURL, target: URL = bundledTyURL,
                                  legacyBinary: URL = legacyTyBinaryURL,
                                  searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "") throws {
        let fm = FileManager.default
        guard (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              fm.isExecutableFile(atPath: target.path) else {
            throw TyShortcutError(message: "The Tally app does not contain an executable ty command.")
        }
        switch tyShortcutStatus(at: link, target: target, legacyBinary: legacyBinary) {
        case .managed: return
        case .legacy: throw TyShortcutError(message: "An earlier Tally ty installation exists and was left unchanged.")
        case .conflict: throw TyShortcutError(message: "Another file already occupies the ty shortcut path.")
        case .absent: break
        }
        for directory in searchPath.split(separator: ":", omittingEmptySubsequences: true) {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("ty")
            if candidate.standardizedFileURL != link.standardizedFileURL,
               fm.isExecutableFile(atPath: candidate.path) {
                throw TyShortcutError(message: "Another ty command is on PATH at \(candidate.path).")
            }
        }
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        // createSymbolicLink fails if anything appeared at the path since the status check.
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
    }

    nonisolated static func removeTyShortcut(at link: URL = tyShortcutURL, target: URL = bundledTyURL,
                                 legacyBinary: URL = legacyTyBinaryURL) throws {
        switch tyShortcutStatus(at: link, target: target, legacyBinary: legacyBinary) {
        case .absent: return
        case .managed:
            guard unlink(link.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        case .legacy: throw TyShortcutError(message: "An earlier Tally ty installation exists and was left unchanged.")
        case .conflict: throw TyShortcutError(message: "The ty shortcut is not managed by this Tally app.")
        }
    }
}

// The `tally` command itself: a symlink at /usr/local/bin onto the CLI inside the app bundle (the
// VS Code "install 'code' command" pattern), with tab completion going in beside it
// (IntegrationsCompletion.swift).
//
// THE ONE PATH IN THIS WHOLE SET THAT IS SHARED WITH THE REST OF THE MACHINE. Every other
// integration writes files of its own, in directories only it and the user's harness care about, so
// "is it installed" and "is it ours" are the same question there. Here they are not: `tally` is a
// name, and another program may already hold it. So what is at that path is asked as a shape rather
// than as a yes or no (`CLIToolPresence`), and the answer gates the row's Remove button AND the
// removal underneath it - a press offered under the word Remove used to delete a file this app
// never wrote (codex review, 2026-08-13).
extension IntegrationsStore {
    /// What is at `/usr/local/bin/tally`, asked once and read twice: the word the row carries, and
    /// whether a Remove press is allowed to delete what is there.
    ///
    /// The status alone cannot answer the second question, because `broken` covers two situations
    /// that want opposite answers: a link of ours whose target has gone (Remove is exactly right)
    /// and a regular file somebody else put at that path (Remove would delete a stranger's
    /// program). So both readers ask this instead, off ONE look at the filesystem, and the badge
    /// and the buttons can never disagree about what is there.
    enum CLIToolPresence: Equatable {
        /// Nothing at that path.
        case absent
        /// A symlink, which is the only shape this integration ever installs - and the only one it
        /// takes away. The destination comes with it because a link whose target has gone is still
        /// ours to remove; that is the state Reinstall repairs.
        ///
        /// Deliberately the same judgement the row's word is made on, symlink-ness and no more: a
        /// link a package manager made to its own `tally` is read as ours here, exactly as the row
        /// has always read it as installed. `cliToolIsAppManaged` is the stricter title deed (our own
        /// bundle, or the manifest plus our signature on what the link points at) and is what the
        /// completion install gates on; using it here
        /// would let the row say "Installed" over a button that refuses, which is a worse lie than
        /// the one it would fix.
        case link(destination: String)
        /// A regular file (or a directory) at that path: somebody else's, and never deleted.
        case foreignFile

        /// Whether a Remove press may act on this. The guard is in `removeCLISymlink`; this is the
        /// same answer the row asks for, so it can leave the button off in the first place.
        var mayBeRemoved: Bool { if case .link = self { return true }; return false }
    }

    /// What is at the CLI path. Takes the path so the answer can be asserted against a test's own
    /// file rather than against the one directory this machine's users keep their programs in.
    static func detectCLIToolPresence(at url: URL = cliSymlinkURL) -> CLIToolPresence {
        let fm = FileManager.default
        // The link is asked for FIRST, because `fileExists` follows symlinks: a link of ours whose
        // target has gone answers no to it, and reading that as "nothing there" would drop the row
        // to not-installed over a dangling link still sitting on the PATH.
        if let destination = try? fm.destinationOfSymbolicLink(atPath: url.path) {
            return .link(destination: destination)
        }
        return fm.fileExists(atPath: url.path) ? .foreignFile : .absent
    }

    /// The row's word for one presence. Pure, so what the buttons do about it is assertable.
    ///
    /// `remembered` is the completion receipt. A link already gone while a completion file would not
    /// delete is a removal half done, and the receipt is its retry list: without it the row read
    /// not installed, offered no Remove, and nothing could press the retry (fc21d175).
    static func detectCLITool(_ presence: CLIToolPresence, remembered: [String]) -> Status {
        switch presence {
        case .absent:
            return receiptResidueStatus(remembered.contains { completionPathOutstanding($0) })
        case .foreignFile:
            return .broken(L("Not a symlink Tally manages"))   // a real file someone else put there
        case let .link(destination):
            return FileManager.default.fileExists(atPath: destination)
                ? .installed
                : .broken(L("Link target is missing"))
        }
    }

    /// Whether the Remove press is offered: the link is ours to take, or it is already gone and the
    /// completion receipt still holds a file the last removal could not delete.
    static func cliToolRemovable(presence: CLIToolPresence, status: Status) -> Bool {
        presence.mayBeRemoved || (presence == .absent && status.offersRemoval)
    }

    /// Read off the two values the last refresh stored, so the view body does no IO.
    var cliToolRemovable: Bool { Self.cliToolRemovable(presence: cliToolPresence, status: cliToolStatus) }

    /// The bundled CLI binary (Contents/Helpers/tally, embedded by the release pipeline).
    /// Internal (not private): the `/tally-account` hook is registered with an absolute path to it,
    /// so it works whether or not the /usr/local/bin link was ever installed.
    static var bundledCLIURL: URL {
        Bundle.main.bundleURL.appendingPathComponent(BuildVariant.bundledCLIRelativePath)
    }

    /// - Parameter followUps: what "Install all" wants to run after this one. They need the link to
    ///   exist (`guardCLIDeliverable`), so on a machine that has to ask for the administrator's
    ///   password first they wait for the answer instead of running into a link not yet made.
    func installCLITool(followedBy followUps: [() -> Void] = []) {
        guard guardNotDev() else { return }
        guard cliElevationTask == nil else { return }   // the password window is already up
        lastError = nil
        do {
            guard FileManager.default.fileExists(atPath: Self.bundledCLIURL.path) else {
                throw NSError(domain: "tally", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: L("This build does not bundle the CLI"),
                ])
            }
            do {
                try Self.linkCLIDirectly(to: Self.bundledCLIURL)
            } catch {
                // A fresh Mac has no /usr/local/bin, and Foundation reports that as "The file
                // "tally" doesn't exist." (B-3748). Ask the system for the administrator instead.
                guard let block = Self.linkNeedsElevation(error) else { throw error }
                startElevatedInstall(block: block, followUps: followUps)
                return
            }
            finishCLIInstall()
        } catch {
            settleCLIInstall(failure: error, followUps: followUps)
            return
        }
        settleCLIInstall(failure: nil, followUps: followUps)
    }

    /// Refresh, run the follow-ups, and only then show the failure: they clear the error line on
    /// their way in, so a message set before them never reaches the screen and "Install all" would
    /// leave a row not installed with no banner (B-3749 P4). Internal so a test can drive it.
    func settleCLIInstall(failure: Error?, followUps: [() -> Void]) {
        refresh()
        runKeepingErrors(followUps)
        if let failure { showCLIInstallError(failure.localizedDescription) }
    }

    /// Runs a batch of installs and leaves every failure on the banner, one per line. Each install
    /// clears the error line on its way in, so run one after another the last row's result was all
    /// that survived (B-4764).
    func runKeepingErrors(_ actions: [() -> Void]) {
        lastError = nil
        var errors: [String] = []
        for action in actions {
            action()
            if let error = lastError, !errors.contains(error) { errors.append(error) }
        }
        lastError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    /// Whether a row is one Install all cannot fill: nothing is installed and its provider has no
    /// account on this Mac. Such a row stays out of the header's set, so a Mac whose only gaps are
    /// these shows no Install all button to press into an error (B-4764). `provider` is nil for rows
    /// that need no account.
    static func installAllSkips(status: Status, provider: AccountProvider?, noClaude: Bool, noCodex: Bool) -> Bool {
        guard status == .notInstalled, let provider else { return false }
        return provider == .claude ? noClaude : noCodex
    }

    enum AccountProvider { case claude, codex }

    /// The banner, remembered as the CLI install's own so `refresh()` can take back exactly it (B-4197).
    private func showCLIInstallError(_ message: String) {
        lastError = message
        cliInstallErrorText = message
    }

    private func finishCLIInstall() {
        recordManifest(Self.cliToolManifest, paths: [Self.cliSymlinkURL.path])
        // Tab completion goes in with the command, not through a button of its own: it is the
        // same integration, and one nobody knows to ask for (IntegrationsCompletion.swift).
        // Detached from the press because it asks two processes for their answers; the link
        // above is already installed and the row already says so. HELD, so the Remove button
        // can call it off - it is still running long after this press returns.
        completionTask = Task { await installCompletion(explicit: true) }
    }

    private func startElevatedInstall(block: CLILinkBlock, followUps: [() -> Void]) {
        let target = Self.bundledCLIURL
        cliElevationTask = Task {
            let outcome = await Task.detached { Self.linkCLIElevated(to: target, block: block) }.value
            cliElevationTask = nil
            if outcome == .succeeded { finishCLIInstall() }
            refresh()
            runKeepingErrors(followUps)
            // After the follow-ups, which clear the error line on their way in.
            if let message = Self.cliInstallMessage(outcome, target: target) { showCLIInstallError(message) }
        }
    }

    /// Takes the CLI link away, and REFUSES TO TAKE ANYTHING ELSE AWAY. Returns false when there
    /// was nothing of ours at that path, which is not an error: an absent link is a removal already
    /// done, and a regular file there is somebody else's program.
    ///
    /// Over the path it is handed, so the refusal can be asserted against a file on a test's own
    /// disk. This is the guard that matters, because it is where the deletion actually happens: the
    /// row leaving the button off is the courtesy, and a button that is off is one press of a stale
    /// view away from being on.
    @discardableResult
    static func removeCLISymlink(at url: URL = cliSymlinkURL) throws -> Bool {
        guard detectCLIToolPresence(at: url).mayBeRemoved else { return false }
        try FileManager.default.removeItem(at: url)
        return true
    }

    func removeCLITool() {
        guard guardNotDev() else { return }
        guard cliElevationTask == nil else { return }
        lastError = nil
        // WHOSE FILE IT IS, BEFORE ANYTHING IS TOUCHED. A row reads broken for two unlike reasons,
        // and one of them is a `tally` somebody else installed at that path: uninstalling Tally is
        // not a licence to delete another program. The refusal is out loud, because a Remove press
        // that does nothing and says nothing reads as a removal that happened - the row would go on
        // saying broken with no explanation anywhere on screen.
        //
        // Asked of the disk rather than of `cliToolPresence`, which is as old as the last refresh:
        // the file this press is about may have been replaced since the row was drawn.
        guard Self.detectCLIToolPresence() != .foreignFile else {
            lastError = L("/usr/local/bin/tally is not a symlink Tally installed, so nothing was removed.")
            refresh()
            return
        }
        do {
            // The install this press is undoing may still be in flight: it waits on two child
            // processes, so a Remove pressed straight after an Install arrives while that task is
            // suspended. Cancelling is the polite half; the half that actually holds is the task
            // re-asking whether the CLI is still ours before it writes, which this whole block
            // answers for, being one synchronous run of the main actor (IntegrationsCompletion.swift).
            completionTask?.cancel()
            if let failure = removeCompletion() { lastError = failure.localizedDescription }
            try Self.removeCLISymlink()
            recordManifest(Self.cliToolManifest, paths: nil)
        } catch {
            // The link an elevated install made sits in a folder only the administrator can write.
            if Self.linkNeedsElevation(error) == .notWritable {
                startElevatedRemoval()
                return
            }
            lastError = error.localizedDescription
        }
        refresh()
    }

    private func startElevatedRemoval() {
        cliElevationTask = Task {
            let outcome = await Task.detached { Self.unlinkCLIElevated() }.value
            cliElevationTask = nil
            if outcome == .succeeded {
                recordManifest(Self.cliToolManifest, paths: nil)
            } else {
                lastError = Self.cliRemoveMessage(outcome)
            }
            refresh()
        }
    }
}
