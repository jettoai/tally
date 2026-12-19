import Foundation
import Darwin

// The administrator half of the CLI link (IntegrationsCLITool.swift): the password window, the
// elevated link and unlink, and the sentences a refused install is reported with. Moved out
// verbatim when that file went past the 500-line limit.

// MARK: - The administrator prompt (B-3748)
//
// A Mac that never ran Homebrew has no /usr/local/bin, and `/usr/local` belongs to root, so the
// plain `createSymbolicLink` in IntegrationsCLITool.swift cannot make it. The VS Code "install 'code' command" answer is
// the one used here: try the plain way, and only when the failure is of that kind ask the system
// for the administrator's password, once, from the press. The link cannot move to a folder of the
// user's own: the status line and the Codex hooks write `/usr/local/bin/tally` into settings.
extension IntegrationsStore {
    /// Why the plain link could not be made, which is what the password window says.
    enum CLILinkBlock: Equatable { case folderMissing, notWritable }
    /// What the privileged step reported. The detail of a failure is for logs, never for the screen.
    /// `foreignFile`: the guard in `linkScript` found a file of somebody else's at the link path.
    typealias CLIElevationResult = AdminShell.Result
    enum CLIElevatedAction: Equatable {
        case link(directory: String, target: String, link: String)
        case unlink(link: String)
    }
    /// What the user is told about, after the disk has been asked rather than the executor.
    enum CLIElevatedOutcome: Equatable { case succeeded, cancelled, foreignFile, failed }

    /// The privileged step, injectable so the suite never raises a password window.
    struct CLIElevator: Sendable {
        let run: @Sendable (_ action: CLIElevatedAction, _ prompt: String) -> CLIElevationResult
        static let administratorPrompt = CLIElevator { IntegrationsStore.runOsascript($0, $1) }
    }

    /// Thrown by the plain link for a file that is not ours; the banner is the elevated path's own.
    struct CLIForeignFileError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// The plain way, exactly as the install always did it.
    nonisolated static func linkCLIDirectly(at link: URL = cliSymlinkURL, to target: URL) throws {
        let fm = FileManager.default
        // Same refusal as `linkScript` and `linkCLIElevated`: a regular file at the path is another
        // program's, and a writable /usr/local/bin must not let this path delete it.
        if fm.fileExists(atPath: link.path), (try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil {
            throw CLIForeignFileError(message: cliInstallMessage(.foreignFile, target: target, link: link) ?? "")
        }
        try? fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
    }

    /// What Install would need, asked BEFORE the press so the page can say a password window is
    /// coming (B-4195). nil when the folder is writable. Not-writable covers a missing folder too
    /// (nothing there to write into); the window's own wording is still chosen at press time by
    /// `linkNeedsElevation`, so the two can disagree only by a sentence of warning.
    /// Off the main thread only (`refresh` calls it from a detached task).
    nonisolated static func expectedLinkBlock(
        directory: URL = cliSymlinkURL.deletingLastPathComponent()) -> CLILinkBlock? {
        FileManager.default.isWritableFile(atPath: directory.path) ? nil : .notWritable
    }

    /// nil when the failure is not one an administrator would fix. A link already in the way that
    /// could not be removed surfaces as "exists" from the create that follows it.
    nonisolated static func linkNeedsElevation(_ error: Error) -> CLILinkBlock? {
        let ns = error as NSError
        let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError)
            .flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil }
        if posix == ENOENT { return .folderMissing }
        if posix == EACCES || posix == EPERM || posix == EEXIST { return .notWritable }
        guard ns.domain == NSCocoaErrorDomain else { return nil }
        switch ns.code {
        case NSFileNoSuchFileError: return .folderMissing
        case NSFileWriteNoPermissionError, NSFileWriteFileExistsError: return .notWritable
        default: return nil
        }
    }

    /// Makes the folder and the link as the administrator, then trusts the disk over the executor.
    nonisolated static func linkCLIElevated(at link: URL = cliSymlinkURL, to target: URL,
                                            block: CLILinkBlock,
                                            elevator: CLIElevator = .administratorPrompt) -> CLIElevatedOutcome {
        // As root, `ln -sf` would replace a program somebody else put at this path; the plain way
        // never did that from a folder it could not write. Asked before the password window opens,
        // and asked again inside the privileged script (`linkScript`) against a change in between.
        let fm = FileManager.default
        if fm.fileExists(atPath: link.path), (try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil {
            return .foreignFile
        }
        let prompt = block == .folderMissing
            ? L("Tally needs to create the /usr/local/bin folder and link the tally command into it.")
            : L("Tally needs administrator rights to link the tally command into /usr/local/bin.")
        let action = CLIElevatedAction.link(directory: link.deletingLastPathComponent().path,
                                            target: target.path, link: link.path)
        switch elevator.run(action, prompt) {
        case .cancelled: return .cancelled
        case .foreignFile: return .foreignFile
        case .failed: return .failed
        case .done:
            return (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == target.path
                ? .succeeded : .failed
        }
    }

    /// Takes the link away as the administrator. Only ever a symlink (`[ -L ]`), like the plain way.
    nonisolated static func unlinkCLIElevated(at link: URL = cliSymlinkURL,
                                              elevator: CLIElevator = .administratorPrompt) -> CLIElevatedOutcome {
        let prompt = L("Tally needs administrator rights to remove the tally command from /usr/local/bin.")
        switch elevator.run(.unlink(link: link.path), prompt) {
        case .cancelled: return .cancelled
        case .foreignFile, .failed: return .failed
        case .done:
            return (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil
                ? .succeeded : .failed
        }
    }

    /// The banner for an install that did not happen: plain words and the command to run instead,
    /// never the system's own message.
    nonisolated static func cliInstallMessage(_ outcome: CLIElevatedOutcome, target: URL,
                                              link: URL = cliSymlinkURL) -> String? {
        let command = manualInstallCommand(target: target, link: link)
        switch outcome {
        case .succeeded:
            return nil
        case .foreignFile:
            // Never the install command: it would replace the other program. The two commands
            // here only look at the file and move it aside, and the user decides.
            return String(format: L("Another program already has a file named tally in /usr/local/bin. Tally did not touch it, so the command line tool was not installed. To see what it is, run “%@” in Terminal. If you do not need it, move it aside with “%@”; if a file named tally.old is already there, Terminal asks before replacing it. Then press Install."),
                          "ls -l \(shellWord(link.path))", "sudo mv -i \(shellWord(link.path)) \(shellWord(link.path + ".old"))")
        case .cancelled:
            return String(format: L("The command line tool was not installed because the administrator password request was cancelled. Press Install to try again, or run this in Terminal: %@"), command)
        case .failed:
            return String(format: L("The command line tool could not be installed with administrator rights. Run this in Terminal to install it: %@"), command)
        }
    }

    nonisolated static func cliRemoveMessage(_ outcome: CLIElevatedOutcome, link: URL = cliSymlinkURL) -> String? {
        let command = "sudo rm \(shellWord(link.path))"
        switch outcome {
        case .succeeded:
            return nil
        case .cancelled:
            return String(format: L("The command line tool was not removed because the administrator password request was cancelled. Press Remove to try again, or run this in Terminal: %@"), command)
        case .foreignFile, .failed:
            // The executor's detail is for logs; all that is known is that the privileged step did not do it.
            return String(format: L("The command line tool was not removed because Tally could not remove it without administrator rights. Press Remove to try again, or run this in Terminal: %@"), command)
        }
    }

    /// The banner for `-TallyCLIInstallPreview <cancelled|failed|foreign|remove-failed>`
    /// (IntegrationsCapture), so each can be looked at without a password window. The same
    /// functions the real outcomes go through, on the path a release app has the tool at.
    nonisolated static func cliInstallPreviewMessage(_ name: String) -> String? {
        let tool = URL(fileURLWithPath: "/Applications/Tally.app")
            .appendingPathComponent(BuildVariant.bundledCLIRelativePath)
        switch name {
        case "cancelled": return cliInstallMessage(.cancelled, target: tool)
        case "failed": return cliInstallMessage(.failed, target: tool)
        case "foreign": return cliInstallMessage(.foreignFile, target: tool)
        case "remove-failed": return cliRemoveMessage(.failed)
        default: return nil
        }
    }

    nonisolated static func manualInstallCommand(target: URL, link: URL = cliSymlinkURL) -> String {
        "sudo mkdir -p \(shellWord(link.deletingLastPathComponent().path)) && sudo ln -sf "
            + "\(shellWord(target.path)) \(shellWord(link.path))"
    }

    /// A path as one shell word: bare when it needs no quoting, single-quoted otherwise.
    nonisolated static func shellWord(_ path: String) -> String {
        let plain = path.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }
        return plain ? path : "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated static func elevationResult(exitCode: Int32, stderr: String) -> CLIElevationResult {
        AdminShell.result(exitCode: exitCode, stderr: stderr, foreignMarker: foreignFileMarker)
    }

    /// What the administrator runs, as `sh -c <script> sh <dir> <target> <link>`. Never replaces a
    /// file that is not a symlink: a program of somebody else's at that path is left as it is.
    nonisolated static let foreignFileMarker = "tally-foreign-file"
    nonisolated static let linkScript = """
        if [ -e "$3" ] && [ ! -L "$3" ]; then echo \(foreignFileMarker) >&2; exit 3; fi; \
        /bin/mkdir -p "$1" && /bin/ln -sfh "$2" "$3"
        """
    nonisolated static let unlinkScript = #"if [ -L "$1" ]; then /bin/rm "$1"; fi"#

    /// The link or unlink as root, through the shared password window (AdminShell.swift).
    nonisolated static func runOsascript(_ action: CLIElevatedAction, _ prompt: String) -> CLIElevationResult {
        let script: String
        let paths: [String]
        switch action {
        case let .link(directory, target, link):
            script = linkScript
            paths = [directory, target, link]
        case let .unlink(link):
            script = unlinkScript
            paths = [link]
        }
        return AdminShell.run(script: script, arguments: paths, prompt: prompt, foreignMarker: foreignFileMarker)
    }
}
