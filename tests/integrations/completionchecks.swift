import Foundation

// The tab completion that goes in with the command line tool (IntegrationsCompletion.swift).
//
// WHAT IS ASSERTED HERE is everything about that install except the process spawns: which directory
// is chosen given what the machine has, whose file may be written or deleted, and when a write is
// wanted at all. The two spawns (asking zsh for its default fpath, asking the bundled CLI for the
// script) are the parts that need a machine rather than a fixture, and every decision they feed is
// a pure function above them for exactly that reason.
//
// NOTHING HERE WRITES OUTSIDE A TEMPORARY DIRECTORY. The real destinations are system-wide and
// shared with the user's own shell, so they are named only as strings to a pure chooser.
@MainActor
func runCompletionChecks(tmp: URL) throws {
    let fm = FileManager.default

    // MARK: The directory: usable first, and a searched one ahead of a merely usable one.

    let brew = IntegrationsStore.completionDirectoryCandidates[0]
    let local = IntegrationsStore.completionDirectoryCandidates[1]
    /// The chooser with both filesystem facts defaulted to yes, so each check names only the one it
    /// is about.
    func chosen(fpath: [String], isDirectory: (String) -> Bool = { _ in true },
                isWritable: (String) -> Bool = { _ in true }) -> String? {
        IntegrationsStore.completionDirectory(fpath: fpath, isDirectory: isDirectory,
                                              isWritable: isWritable)
    }
    check("the candidates are the two site-functions prefixes, Homebrew's first",
          brew == "/opt/homebrew/share/zsh/site-functions"
              && local == "/usr/local/share/zsh/site-functions"
              && IntegrationsStore.completionDirectoryCandidates.count == 2)
    check("with both on the fpath and both present, Homebrew's prefix wins",
          chosen(fpath: [brew, local]) == brew)
    // The machine this was written on: Homebrew is installed, so its directory EXISTS, but a zsh
    // started with no configuration does not search it - and one that IS searched is right there.
    check("a searched directory beats an unsearched one that also exists",
          chosen(fpath: [local]) == local)
    check("…and one that is searched but does not exist loses to one that does",
          chosen(fpath: [brew, local], isDirectory: { $0 == local }) == local)
    // The second rank, and the reason it exists: the fpath answer comes from /bin/zsh, so a machine
    // whose login shell is Homebrew's own zsh searches a directory this process never hears about.
    // Writing nothing there would make the feature a no-op on exactly those machines.
    check("with nothing searched, a usable candidate is still taken, Homebrew's first",
          chosen(fpath: ["/usr/share/zsh/site-functions"]) == brew)
    check("…and an fpath that could not be read at all is that same case",
          chosen(fpath: []) == brew)
    // Writability is part of the choice, not something the write discovers: a root-owned Homebrew
    // prefix must hand the answer on rather than take it and throw.
    check("an unwritable directory is passed over for one that can be written",
          chosen(fpath: [brew, local], isWritable: { $0 == local }) == local)
    check("nowhere to put it is an answer, not a guess",
          chosen(fpath: [brew, local], isDirectory: { _ in false }) == nil)
    check("…as is a pair of directories that are all there but none of them writable",
          chosen(fpath: [brew, local], isWritable: { _ in false }) == nil)

    // MARK: Whose file this is.

    // Read off the script the binary actually prints, so the marker cannot drift from it: this is
    // the source of the constant `tallyCompletionZshTemplate`, which the CLI target compiles and
    // this harness does not (Completion.swift lives on the other side of the seam). The overlay
    // marker line is dropped, matching what the public CLI prints.
    let root = URL(fileURLWithPath: #filePath)          // tests/integrations/completionchecks.swift
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = (try? String(contentsOf: root.appendingPathComponent("TallyCLI/Completion.swift"),
                              encoding: .utf8)) ?? ""
    let script: String = {
        guard let start = source.range(of: "let tallyCompletionZshTemplate = #\"\"\"\n"),
              let end = source.range(of: "\n\"\"\"#", range: start.upperBound ..< source.endIndex)
        else { return "" }
        return (String(source[start.upperBound ..< end.lowerBound]) + "\n")
            .replacingOccurrences(of: "    @OVERLAY_COMMANDS@\n", with: "")
    }()
    // The extractor's own sanity first: a marker that stopped matching would find nothing and let
    // every check below pass by saying nothing about anything.
    check("the completion script was really read off its source",
          script.hasPrefix("#compdef tally\n") && script.count > 2000)
    check("the script this binary prints is recognised as ours",
          IntegrationsStore.completionFileIsOurs(script))
    check("somebody else's completion for the same command is not",
          !IntegrationsStore.completionFileIsOurs("#compdef tally\n_arguments '*: :_files'\n"))
    check("…nor is a file that carries the marker without being one",
          !IntegrationsStore.completionFileIsOurs("# tally-completion notes\n#compdef tally\n"))
    check("…nor a completion for a command whose name starts the same way",
          !IntegrationsStore.completionFileIsOurs("#compdef tallyman\n# tally-completion\n"))

    // MARK: Whose CLI is on the PATH at all.
    //
    // The launch-time pass writes beside a command THIS app installed and no other. `detectCLITool`
    // cannot answer that - it asks whether a symlink's target exists, and a Homebrew tally says yes,
    // which had the app writing into a shared directory for somebody who never pressed anything of
    // ours (review, 2026-08-11).

    let link = "/usr/local/bin/tally"
    let bundled = "/Applications/Tally.app/Contents/Helpers/tally"
    let moved = "/Applications/Other/Tally.app/Contents/Helpers/tally"
    /// The signing check as a fixture: `signed` is the set of paths the real one would say yes to,
    /// so each case below names only whether the program at that path is ours today.
    func isOurs(recorded: [String], destination: String?, bundled: String = bundled,
                signed: Set<String> = []) -> Bool {
        IntegrationsStore.cliToolIsOurs(recorded: recorded, destination: destination,
                                        bundled: bundled, link: link,
                                        signedByUs: { signed.contains($0) })
    }
    // The direct proof needs no signature: the destination IS the CLI in this bundle, which is the
    // path this app links to and the one it would have to have written.
    check("a link pointing at the CLI inside this bundle is ours",
          isOurs(recorded: [], destination: bundled))
    check("…and one we recorded is ours even after the app moved out from under it",
          isOurs(recorded: [link], destination: "/Volumes/Old/Tally.app/Contents/Helpers/tally",
                 signed: ["/Volumes/Old/Tally.app/Contents/Helpers/tally"]))
    // The manifest is a record of an INSTALL, not of what is at that path today. `brew link
    // --overwrite` (or anything else) replaces the symlink and leaves the record exactly where it
    // was, and the registration downstream of this answer runs the program at that path on every
    // prompt and every tool call (codex review of 72ebfc6).
    check("a recorded path whose link a package manager has since taken over is not ours",
          !isOurs(recorded: [link], destination: "/opt/homebrew/Cellar/tally/1.0/bin/tally"))
    check("…nor when it was taken over by a relative link into the same prefix",
          !isOurs(recorded: [link], destination: "../Cellar/tally/1.0/bin/tally"))
    // The case the manifest proof exists for, which is the app having MOVED: a different directory,
    // the same signature underneath.
    check("…while a link into the same bundle somewhere else is still ours after the app moved",
          isOurs(recorded: [link], destination: moved, signed: [moved]))
    // THE HOLE THIS CLOSED. The proof used to be the tail of the path
    // (`<something>/Tally.app/Contents/Helpers/tally`), so anybody who named a directory `Tally.app`
    // and put a binary in it passed it, and the hooks downstream would then run that binary on every
    // prompt. The shape is identical here and the answer is no, because the signature is not.
    check("a path shaped exactly like ours, carrying somebody else's signature, is not ours",
          !isOurs(recorded: [link], destination: moved))
    check("a signature with no record of our ever installing that link is not enough",
          !isOurs(recorded: [], destination: moved, signed: [moved]))
    check("a package manager's tally is not this app's, however installed it looks",
          !isOurs(recorded: [], destination: "/opt/homebrew/Cellar/tally/1.0/bin/tally"))
    check("…and a record of some OTHER path does not make it ours either",
          !isOurs(recorded: ["/opt/homebrew/bin/tally"],
                  destination: "/opt/homebrew/Cellar/tally/1.0/bin/tally",
                  signed: ["/opt/homebrew/Cellar/tally/1.0/bin/tally"]))
    check("…nor does a real file somebody put there, which is no symlink at all",
          !isOurs(recorded: [link], destination: nil))

    // MARK: The signing check itself, against binaries every machine has.
    //
    // ASKED OF REAL BINARIES rather than mocked, because the thing worth asserting is that the
    // Security calls are wired up at all: a designated requirement taken off one program and checked
    // against another is the whole mechanism, and a stub that returned true would look exactly like
    // a working one everywhere else in this file. /bin/ls and /bin/cat are both Apple signed, which
    // is the case a shape test cannot tell apart and this one can.
    check("a binary satisfies its own designated requirement",
          IntegrationsStore.codeSignedLike("/bin/ls", reference: "/bin/ls"))
    check("…and another program signed by the same authority does not",
          !IntegrationsStore.codeSignedLike("/bin/cat", reference: "/bin/ls"))
    check("nothing at the path is not ours",
          !IntegrationsStore.codeSignedLike("/no/such/tally", reference: "/bin/ls"))
    check("…and neither is anything at all when the reference cannot be read",
          !IntegrationsStore.codeSignedLike("/bin/ls", reference: "/no/such/bundled"))

    // MARK: Every architecture, not the one this process happens to be running.
    //
    // The slices of a universal binary carry their own signatures and can be signed by different
    // people, and a validity check looks only at the slice matching the current process unless it is
    // told otherwise. The shipped CLI is arm64 and x86_64, so a file whose arm64 half is genuinely
    // ours and whose x86_64 half is a stranger's would pass on this machine and then run the
    // stranger's half under Rosetta, in a hook, on every prompt (codex review of dd404cc).
    //
    // ASSERTED WITH A FILE BUILT FOR IT, because a flag is invisible from the outside: `lipo` puts
    // the slices of two Apple-signed system binaries into one file, which is that attack exactly.
    // THE CONTROL IS HALF THE ASSERTION - /bin/ls taken apart and put back together has to still
    // pass, or a no from the mixed file would only be saying that repackaging breaks a seal.
    let installer = (try? String(contentsOf: root.appendingPathComponent(
        "Tally/Stores/IntegrationsCompletion.swift"), encoding: .utf8)) ?? ""
    func lipo(_ arguments: [String]) -> String? {
        let output = Pipe(), process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lipo")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        process.waitUntilExit()
        return process.terminationStatus == 0 ? (text ?? "") : nil
    }
    func slices(_ binary: String) -> [String] {
        (lipo(["-archs", binary]) ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
    }
    /// The files, or nil on a machine that cannot cut one up: no `lipo`, or a `/bin/ls` and
    /// `/bin/cat` with fewer than two architectures in common. The source check below is what is
    /// left there, and it is what a removal of the flags changes.
    ///
    /// BOTH ORIENTATIONS ARE BUILT, and asserting only one would have proved nothing: a mixed file
    /// whose FOREIGN half is the one this process runs is rejected by the default flags too, so the
    /// arrangement that catches a missing `kSecCSCheckAllArchitectures` is the one where the slice
    /// this machine runs is genuinely ours. Which of the two that is depends on the host, so both
    /// are made and both have to be refused, and no test here has to know what it is running on.
    func mixedArchitectureFixtures() -> (control: String, mixed: [String])? {
        let catSlices = Set(slices("/bin/cat"))
        let shared = slices("/bin/ls").filter(catSlices.contains)
        guard shared.count >= 2 else { return nil }
        func thin(_ binary: String, _ arch: String, _ name: String) -> String? {
            let out = tmp.appendingPathComponent(name).path
            return lipo([binary, "-thin", arch, "-output", out]) == nil ? nil : out
        }
        guard let oursFirst = thin("/bin/ls", shared[0], "ls-\(shared[0])"),
              let oursSecond = thin("/bin/ls", shared[1], "ls-\(shared[1])"),
              let theirsFirst = thin("/bin/cat", shared[0], "cat-\(shared[0])"),
              let theirsSecond = thin("/bin/cat", shared[1], "cat-\(shared[1])") else { return nil }
        func fuse(_ first: String, _ second: String, _ name: String) -> String? {
            let out = tmp.appendingPathComponent(name).path
            return lipo(["-create", first, second, "-output", out]) == nil ? nil : out
        }
        guard let control = fuse(oursFirst, oursSecond, "universal-control"),
              let theirsSecondHalf = fuse(oursFirst, theirsSecond, "universal-mixed-second"),
              let theirsFirstHalf = fuse(theirsFirst, oursSecond, "universal-mixed-first")
        else { return nil }
        return (control, [theirsSecondHalf, theirsFirstHalf])
    }
    if let fixtures = mixedArchitectureFixtures() {
        check("a universal binary taken apart and put together again still satisfies its requirement",
              IntegrationsStore.codeSignedLike(fixtures.control, reference: "/bin/ls"))
        check("…while one whose other slice is somebody else's does not, either way round",
              fixtures.mixed.allSatisfy {
                  !IntegrationsStore.codeSignedLike($0, reference: "/bin/ls")
              })
    }
    check("the validity check is asked about every architecture, and strictly",
          installer.contains(
              "SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)"))

    // A relative destination is resolved against the LINK's directory, which is where the kernel
    // resolves it, and not against whatever directory this process happens to be started in.
    check("a relative link target is resolved against the link's own directory",
          IntegrationsStore.resolvedLinkTarget("../Cellar/tally/1.0/bin/tally",
                                               link: URL(fileURLWithPath: link))
              == "/usr/local/Cellar/tally/1.0/bin/tally"
              && IntegrationsStore.resolvedLinkTarget(bundled,
                                                      link: URL(fileURLWithPath: link)) == bundled)

    // MARK: The seam between the two halves, which is a thing that can be wrong on its own.
    //
    // `cliToolIsAppManaged` hands the raw symlink destination to the signing check THROUGH the
    // resolver, and dropping that one call would leave every check above green while answering no
    // to every relative link on the machine. Asserted against a copy of an Apple-signed binary
    // reached the way a package manager writes a link, relatively, from a directory that is not
    // this process's.
    let signedCopy = tmp.appendingPathComponent("ls-copy").path
    let otherCopy = tmp.appendingPathComponent("cat-copy").path
    let linkInTmp = tmp.appendingPathComponent("bin").appendingPathComponent("tally")
    if (try? fm.copyItem(atPath: "/bin/ls", toPath: signedCopy)) != nil,
       (try? fm.copyItem(atPath: "/bin/cat", toPath: otherCopy)) != nil {
        check("a relative link target is resolved before it is asked about, not after",
              IntegrationsStore.linkTargetSignedByUs("../ls-copy", link: linkInTmp,
                                                     reference: "/bin/ls"))
        check("…and resolving it is not the same as accepting it",
              !IntegrationsStore.linkTargetSignedByUs("../cat-copy", link: linkInTmp,
                                                      reference: "/bin/ls"))
    }
    // The one edge left, which no assertion can reach: the closure inside `cliToolIsAppManaged` is
    // over this machine's own symlink and bundle, so what it is wired to is read rather than run.
    check("the machine's own answer goes through the resolver too",
          installer.contains("signedByUs: { linkTargetSignedByUs($0, link: cliSymlinkURL,"))
    // Asked in ONE place, which is the place both entrances go through: a second gate in
    // `autoUpdateCompletion` would be a second spelling of the same rule, free to drift from it.
    check("the install refuses outright to work beside a CLI this app did not put there",
          installer.contains(
              "guard !BuildVariant.isUnshipped, Self.cliToolIsAppManaged() else { return }"))

    // MARK: Whose file this is - the manifest, and nothing else.
    //
    // The marker is in the script the binary PRINTS, so a Homebrew formula shipping that output, or
    // a user who ran the line the row itself offers, has a byte-identical file. Reading the marker as
    // ownership meant recording their path and deleting their file on uninstall (review, 2026-08-11).

    let other = script + "\n# a version this app did not print\n"
    let theirsByHand = script       // the official output, installed by somebody who is not us
    check("a byte-identical file we never recorded is still not ours to write over",
          !IntegrationsStore.completionMayBeWritten(existing: theirsByHand, ownedHere: false,
                                                    explicit: false))
    check("…not even on an Install press, which is the one thing that overrides a deletion",
          !IntegrationsStore.completionMayBeWritten(existing: theirsByHand, ownedHere: false,
                                                    explicit: true))
    check("…and it looks exactly like ours, which is why the marker cannot be the deed",
          IntegrationsStore.completionFileIsOurs(theirsByHand))
    check("a path we recorded, still carrying our shape, is rewritten",
          IntegrationsStore.completionMayBeWritten(existing: other, ownedHere: true,
                                                   explicit: false))
    check("…and one we recorded that somebody has since replaced is left alone",
          !IntegrationsStore.completionMayBeWritten(existing: "#compdef tally\n# theirs now\n",
                                                    ownedHere: true, explicit: false))
    check("nothing there and nothing of ours recorded is a first install",
          IntegrationsStore.completionMayBeWritten(existing: nil, ownedHere: false, explicit: false))
    // The only way to say no to this: there is no button of its own, so a deleted file is the
    // statement, and putting it back within a launch would be a watchdog overriding a person.
    check("nothing there where we DO hold the path is a deliberate delete, and is left alone",
          !IntegrationsStore.completionMayBeWritten(existing: nil, ownedHere: true, explicit: false))
    check("…which an Install press, and only an Install press, overrides",
          IntegrationsStore.completionMayBeWritten(existing: nil, ownedHere: true, explicit: true))
    // The hard constraint, asserted where it is kept: a path reaches the manifest only after this
    // app was allowed to write it, and the branch that walks away from somebody else's file stamps
    // the reconciliation while claiming no path at all.
    check("the write, and the record that follows it, are behind that one question",
          installer.contains("guard Self.completionMayBeWritten(existing: existing, ownedHere: ownedHere,"))
    check("…and a file that is not ours is stamped without a path being claimed",
          installer.contains("if !ownedHere { recordManifest(Self.completionManifest, paths: []) }"))
    check("…with the deed itself read off the manifest, path by path",
          installer.contains("let ownedHere = recorded.contains(file.path)"))

    // MARK: The race between an Install still running and a Remove pressed on top of it.
    //
    // The install hands the main actor back twice while it waits on child processes. A Remove in
    // that window deleted nothing (no manifest yet) and then watched the install put the completion
    // back beside a command that was gone (review, 2026-08-11). Structural, so it is asserted
    // structurally: the same question is asked again after the last await, and nothing between that
    // question and the write may suspend.
    let installBody = installer.components(separatedBy: "func installCompletion").last ?? ""
    let lastAwait = installBody.range(of: "await Self.completionScript()")
    let recheck = installBody.range(of: "guard !Task.isCancelled, Self.cliToolIsAppManaged() else { return }")
    let write = installBody.range(of: "try Self.writeCompletion(script, to: file)")
    check("the body of the install was really found, and all three landmarks in it",
          !installBody.isEmpty && lastAwait != nil && recheck != nil && write != nil)
    if let lastAwait, let recheck, let write {
        check("the write is guarded again after the last await, so a Remove pressed meanwhile wins",
              lastAwait.upperBound < recheck.lowerBound && recheck.upperBound < write.lowerBound)
        check("…and nothing between that guard and the write can hand the actor to anybody else",
              !installBody[recheck.upperBound ..< write.lowerBound].contains("await"))
    }
    // The two presses this task hangs off live with the command they install (clitoolchecks.swift).
    let store = (try? String(contentsOf: root.appendingPathComponent(
        "Tally/Stores/IntegrationsCLITool.swift"), encoding: .utf8)) ?? ""
    check("the install is held rather than let go, so there is something to call off",
          store.contains("completionTask = Task { await installCompletion(explicit: true) }"))
    check("…and Remove calls it off before it takes the command away",
          store.contains("completionTask?.cancel()"))

    // MARK: The launch-time gate, which has to cost nothing in the steady state.

    check("a machine that has never been reconciled is looked at",
          IntegrationsStore.completionNeedsReconciling(stamp: nil, version: "1.2", recorded: [],
                                                       exists: { _ in true }))
    check("…and so is one stamped by an older app, because its CLI is newer than its script",
          IntegrationsStore.completionNeedsReconciling(stamp: "1.1", version: "1.2", recorded: [],
                                                       exists: { _ in true }))
    check("the current stamp over a file we still hold is the steady state: no reads, no processes",
          !IntegrationsStore.completionNeedsReconciling(stamp: "1.2", version: "1.2",
                                                        recorded: ["\(brew)/_tally"],
                                                        exists: { _ in true }))
    // The case the stamp exists for: somebody else owns the `_tally` here, so there is nothing to
    // maintain - and without a stamp of its own every launch would go and ask the CLI about it.
    check("…and so is the current stamp over nothing at all, which is a file that is not ours",
          !IntegrationsStore.completionNeedsReconciling(stamp: "1.2", version: "1.2", recorded: [],
                                                        exists: { _ in false }))
    check("a file we hold that has gone missing is looked at again",
          IntegrationsStore.completionNeedsReconciling(stamp: "1.2", version: "1.2",
                                                       recorded: ["\(brew)/_tally"],
                                                       exists: { _ in false }))

    // MARK: The line the row offers when this could not be done for them.

    let manualInstall = "Tab completion is not installed here; add it with: "
        + "[[ -e \"${fpath[1]}/_tally\" ]] || tally completion zsh > \"${fpath[1]}/_tally\""
    check("the hand-install line the caption shows is this one, spelled the same way",
          installer.contains(
              "L(\"" + manualInstall.replacingOccurrences(of: "\"", with: "\\\"") + "\")"))
    // The reason it is not a bare redirect: the commonest reason this sentence is on screen is that
    // a file IS there, and `>` truncates it - before the command that would refill it has even run.
    check("…refusing a file that is already there rather than truncating it",
          manualInstall.contains("[[ -e \"${fpath[1]}/_tally\" ]] ||"))
    check("…and never offering the redirect on its own",
          !installer.contains("add it with: tally completion zsh >"))
    // Four translations, the same list `AppLocaleSupported` names in the supervisor suite: a string
    // that reaches a person in English on a Japanese machine is a missing translation nobody notices.
    let catalogue = (try? Data(contentsOf: root.appendingPathComponent(
        "Tally/Resources/Localizable.xcstrings")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    let strings = catalogue?["strings"] as? [String: Any] ?? [:]
    check("the string catalogue is readable from this suite", !strings.isEmpty)
    let localizations = ((strings[manualInstall] as? [String: Any])?["localizations"]
        as? [String: Any]) ?? [:]
    let shipped = ["zh-Hant", "zh-Hans", "ja", "ko"]
    check("…and the sentence is in it, in every language Tally ships",
          shipped.allSatisfy { localizations[$0] != nil })
    check("…with the line they are told to run carried through each of them",
          shipped.allSatisfy { language in
              let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
              return (unit?["value"] as? String)?.contains("[[ -e \"${fpath[1]}/_tally\" ]] ||") == true
          })

    // MARK: Writing and removing, in a directory of this test's own.

    let dir = tmp.appendingPathComponent("site-functions")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent(IntegrationsStore.completionFileName)
    check("the file is the name zsh autoloads from", file.lastPathComponent == "_tally")
    check("a first write reports the change", try IntegrationsStore.writeCompletion(script, to: file))
    check("…and puts the script there byte for byte",
          (try String(contentsOf: file, encoding: .utf8)) == script)
    let mode = (try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
    check("…readable by every shell on the machine, not just this user", mode == 0o644)
    check("writing the same script again changes nothing",
          try IntegrationsStore.writeCompletion(script, to: file) == false)
    check("a newer script replaces it", try IntegrationsStore.writeCompletion(other, to: file))

    check("removal takes away a file we wrote", try IntegrationsStore.removeCompletionFile(at: file))
    check("…and it is gone", !fm.fileExists(atPath: file.path))
    check("removing what is not there is not an error",
          try IntegrationsStore.removeCompletionFile(at: file) == false)
    let theirs = "#compdef tally\n# hand-rolled, years old\n"
    try theirs.write(to: file, atomically: true, encoding: .utf8)
    check("a completion somebody else wrote survives our uninstall",
          try IntegrationsStore.removeCompletionFile(at: file) == false
              && (try String(contentsOf: file, encoding: .utf8)) == theirs)

    // MARK: A removal that fails stays on the receipt, so the next Remove can retry it.

    /// Makes `dir` refuse deletions inside it (0555) or lets it through again (0755).
    func lock(_ dir: URL, _ locked: Bool) throws {
        try fm.setAttributes([.posixPermissions: locked ? 0o555 : 0o755], ofItemAtPath: dir.path)
    }
    let stuckDir = tmp.appendingPathComponent("stuck-completion", isDirectory: true)
    try fm.createDirectory(at: stuckDir, withIntermediateDirectories: true)
    let stuck = stuckDir.appendingPathComponent("_tally")
    try script.write(to: stuck, atomically: true, encoding: .utf8)
    try lock(stuckDir, true)
    let failed = IntegrationsStore.removeCompletionFiles([stuck.path])
    check("a completion that will not delete stays on the receipt, with its error",
          failed.remembered == [stuck.path] && failed.failure != nil && fm.fileExists(atPath: stuck.path))
    try lock(stuckDir, false)
    let retried = IntegrationsStore.removeCompletionFiles(failed.remembered ?? [])
    check("the retry removes it and the receipt empties",
          retried.remembered == nil && retried.failure == nil && !fm.fileExists(atPath: stuck.path))

    // The same pass is what the prompt command, its hook and the MCP server receipts use: only the
    // path that failed stays, whatever else went in the same pass.
    let mixed = IntegrationsStore.removalPass(["/a", "/b", "/c"], owes: { $0 == "/b" }) {
        if $0 == "/b" { throw CocoaError(.fileWriteNoPermission) }
    }
    check("a pass keeps just the path that failed", mixed.remembered == ["/b"] && mixed.failure != nil)
    let clean = IntegrationsStore.removalPass(["/a"], owes: { _ in false }) { _ in }
    check("…and an all-clear pass drops the component", clean.remembered == nil && clean.failure == nil)
    // The receipt is decided by what is still owed, not by whether the remover threw.
    let quiet = IntegrationsStore.removalPass(["/a", "/b"], owes: { $0 == "/b" }) { _ in }
    check("a remover that does nothing and does not throw still leaves the owed path, with an error",
          quiet.remembered == ["/b"] && quiet.failure != nil)
    let threwButGone = IntegrationsStore.removalPass(["/a"], owes: { _ in false }) { _ in
        throw CocoaError(.fileWriteNoPermission)
    }
    check("…and a path that threw yet owes nothing leaves, its error still reported",
          threwButGone.remembered == nil && threwButGone.failure != nil)

    // A real prompt command file under a locked folder, through the code removePromptCommands runs.
    let command = IntegrationsStore.promptCommands[0]
    let home = tmp.appendingPathComponent("stuck-home", isDirectory: true)
    let commandFile = IntegrationsStore.promptCommandFile(inHome: home, command: command)
    try fm.createDirectory(at: commandFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try command.markdown.write(to: commandFile, atomically: true, encoding: .utf8)
    try lock(commandFile.deletingLastPathComponent(), true)
    let commandPass = IntegrationsStore.removalPass([commandFile.path], owes: {
        IntegrationsStore.promptCommandPathOutstanding($0, command: command)
    }) {
        try IntegrationsStore.removePromptCommandEveryName(in: URL(fileURLWithPath: $0), command: command)
    }
    check("a prompt command that will not delete stays on its receipt",
          commandPass.remembered == [commandFile.path] && fm.fileExists(atPath: commandFile.path))
    try lock(commandFile.deletingLastPathComponent(), false)

    // The shim script: an absent one is a removed one, a stuck one throws instead of vanishing.
    let shimDir = tmp.appendingPathComponent("stuck-shim", isDirectory: true)
    try fm.createDirectory(at: shimDir, withIntermediateDirectories: true)
    let shimFile = shimDir.appendingPathComponent("claude")
    try IntegrationsStore.shimScript(.claude).write(to: shimFile, atomically: true, encoding: .utf8)
    try lock(shimDir, true)
    var shimThrew = false
    do { try IntegrationsStore.removeShimScript(at: shimFile) } catch { shimThrew = true }
    check("a shim script that will not delete throws and stays", shimThrew && fm.fileExists(atPath: shimFile.path))
    try lock(shimDir, false)
    try IntegrationsStore.removeShimScript(at: shimFile)
    check("…and goes once it can", !fm.fileExists(atPath: shimFile.path))
    check("an absent shim script is not an error", (try? IntegrationsStore.removeShimScript(at: shimFile)) != nil)

    // The receipt writer itself, aimed at a temporary file.
    let receipt = tmp.appendingPathComponent("receipts/manifest.json")
    let stamp = Date(timeIntervalSince1970: 0)
    IntegrationsStore.writeManifest("claudeCompletion", paths: [stuck.path], to: receipt, now: stamp, version: "9.9")
    check("the receipt writer records paths, stamp and version",
          IntegrationsStore.manifestPaths("claudeCompletion", manifest: receipt) == [stuck.path]
              && ((IntegrationsStore.manifestDocument(receipt)["claudeCompletion"] as? [String: Any])?["appVersion"]
                  as? String) == "9.9")
    IntegrationsStore.writeManifest("claudeCompletion", paths: nil, to: receipt, now: stamp, version: "9.9")
    check("paths nil drops the component",
          IntegrationsStore.manifestDocument(receipt)["claudeCompletion"] == nil)

    // The three callers, pinned as text: the instance methods write the real receipt, which no
    // check here may touch, so what they hand `recordManifest` is read off the source.
    func storeSource(_ name: String) -> String {
        (try? String(contentsOfFile: "Tally/Stores/\(name)", encoding: .utf8)) ?? ""
    }
    let shimText = storeSource("IntegrationsShim.swift")
    let promptText = storeSource("IntegrationsPromptCommand.swift")
    check("Remove keeps the completion receipt for what would not delete",
          installer.contains("recordManifest(Self.completionManifest, paths: pass.remembered)"))
    check("…and the shim leaves its receipt alone when the script would not delete",
          shimText.contains("try Self.removeShimScript(at: shim.scriptURL)")
              && shimText.contains("recordManifest(shim.manifestKey, paths: nil)"))
    check("…and the three prompt receipts each keep only their failures",
          promptText.contains("recordManifest(command.commandManifest, paths: commandPass.remembered)")
              && promptText.contains("recordManifest(command.hookManifest, paths: hookPass.remembered)")
              && promptText.contains("recordManifest(Self.mcpServerManifest, paths: serverPass.remembered)")
              && !promptText.contains("paths: nil)\n        // Nothing left to watch"))
}
