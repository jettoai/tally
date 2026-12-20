import Darwin
import Foundation

/// A private PTY between a Codex supervisor and the Codex it launched.
///
/// The relay owns the child side, so a direct send can only reach that exact child. It never uses
/// a process-global keyboard API, a frontmost window, or `TIOCSTI` on a terminal shared with a
/// person. The outer terminal is copied byte for byte into the child's PTY while it is running.
final class CodexInputRelay {
    struct UpgradeCheckpoint: Codable {
        var path: String, outer: Int32, master: Int32, childDevice: UInt64
        var outerMode: Data, windowSize: Data
        var bracketedPaste: Bool, submissionUncertain: Bool, outputTail: [UInt8]
        var inputClassifier: CodexTerminalInputClassifier, startupScreen: CodexStartupScreen.UpgradeCheckpoint
        var spawnedImage: CodexImageIdentity?, imageWatch: Data?, lastHumanInputAt: Date?
    }

    /// No terminal I/O happens during preparation. File descriptors remain owned by this relay.
    func liveState() -> UpgradeCheckpoint? {
        guard !didRestore, didSpawn, slave < 0, master >= 0, outer >= 0, !submissionUncertain else { return nil }
        var mode = savedOuterMode, size = savedWindowSize
        let watch = imageWatch?.liveSnapshot()
        if imageWatch != nil && watch == nil { return nil }
        return UpgradeCheckpoint(path: path, outer: outer, master: master, childDevice: UInt64(childDevice),
                         outerMode: Data(bytes: &mode, count: MemoryLayout<termios>.size),
                         windowSize: Data(bytes: &size, count: MemoryLayout<winsize>.size),
                         bracketedPaste: bracketedPaste, submissionUncertain: submissionUncertain,
                         outputTail: outputTail, inputClassifier: inputClassifier,
                         startupScreen: startupScreen.liveState(), spawnedImage: spawnedImage, imageWatch: watch,
                         lastHumanInputAt: lastHumanInputAt)
    }

    /// This initializer adopts already open descriptors without changing terminal attributes.
    init?(live: UpgradeCheckpoint) {
        guard live.outer >= 0, live.master >= 0, live.outer != live.master,
              live.outerMode.count == MemoryLayout<termios>.size,
              live.windowSize.count == MemoryLayout<winsize>.size,
              live.outputTail.count <= 16, !live.submissionUncertain,
              let screen = CodexStartupScreen(live: live.startupScreen) else { return nil }
        var mode = termios(), size = winsize(), outerInfo = stat(), stdinInfo = stat(), slaveInfo = stat()
        guard fstat(live.outer, &outerInfo) == 0, isatty(live.outer) == 1,
              fstat(STDIN_FILENO, &stdinInfo) == 0, outerInfo.st_rdev == stdinInfo.st_rdev,
              stat(live.path, &slaveInfo) == 0, UInt64(slaveInfo.st_rdev) == live.childDevice,
              fcntl(live.master, F_GETFD) >= 0 else { return nil }
        let watch = live.imageWatch.flatMap { codexImageWatchRestore(data: $0) }
        guard live.imageWatch == nil || watch != nil else { return nil }
        _ = withUnsafeMutableBytes(of: &mode) { live.outerMode.copyBytes(to: $0) }
        _ = withUnsafeMutableBytes(of: &size) { live.windowSize.copyBytes(to: $0) }
        path = live.path; outer = live.outer; master = live.master
        childDevice = dev_t(truncatingIfNeeded: live.childDevice); slave = -1
        savedOuterMode = mode; savedWindowSize = size; didSpawn = true
        bracketedPaste = live.bracketedPaste; submissionUncertain = live.submissionUncertain
        outputTail = live.outputTail; inputClassifier = live.inputClassifier; startupScreen = screen
        spawnedImage = live.spawnedImage; imageWatch = watch; lastHumanInputAt = live.lastHumanInputAt
    }

    /// The slave PTY the child owns. This is published only after `terminalReady` proves the child
    /// still owns this generation and is its foreground process group.
    let path: String

    private let outer: Int32
    private let master: Int32
    private let childDevice: dev_t
    private var slave: Int32
    private var savedOuterMode: termios
    private var savedWindowSize: winsize
    private var didRestore = false
    private var didSpawn = false
    private var bracketedPaste = false
    private var submissionUncertain = false
    private var outputTail: [UInt8] = []
    private var inputClassifier = CodexTerminalInputClassifier()
    /// What Codex drew before its composer, for the startup-screen wait (CodexStartupScreen.swift),
    /// sized to the PTY.
    private(set) var startupScreen: CodexStartupScreen
    // Binding is permanent for this child, including across a live supervisor upgrade.
    var trackingStartup = true
    /// The file `program` named when the child was spawned, stat'ed BEFORE the spawn and so before the
    /// child's exec: the image the Esc version proof is about (CodexImageVersion.swift). Right after the
    /// spawn the child is still the tally trampoline, so it cannot be read from the process. nil when it
    /// could not be stat'ed (a bare name nothing on PATH matched), which refuses the proof.
    private(set) var spawnedImage: CodexImageIdentity?
    /// The same executable as a watch on the entry it was launched through, taken at the same moment:
    /// the supervisor hands it to the self-update gate to learn the file was replaced (#34).
    private(set) var imageWatch: CodexImageWatch?
    /// Every chunk of Codex output, in order, before it is copied to the real terminal. Passive: the
    /// receiver reads Codex's own lifecycle reports (CodexWindowState.swift) and the relay never
    /// writes anything because of them.
    var onOutput: (([UInt8]) -> Void)?

    /// A real keyboard edit observed while relaying. Terminal replies, focus changes and mouse
    /// reports deliberately do not become a draft stamp.
    private(set) var lastHumanInputAt: Date?
    /// A late receipt for the previous prompt cannot clear an edit to the next one.
    var updateEditPending: Bool { inputClassifier.updateEditPending }
    /// An incomplete input escape sequence is not evidence that the composer is clear. The
    /// supervisor holds queued input until it can classify the remainder on a later pump.
    var inputPending: Bool { inputClassifier.pending }

    /// `true` only after Codex has opted into bracketed paste and the relay still owns an open PTY.
    var canSend: Bool { !didRestore && didSpawn && !submissionUncertain && bracketedPaste && master >= 0 }

    init?() {
        guard isatty(STDIN_FILENO) == 1, let outerName = ttyname(STDIN_FILENO) else { return nil }
        let outerPath = String(cString: outerName)
        let outer = open(outerPath, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard outer >= 0 else { return nil }

        var opened = stat(), standardInput = stat(), process = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard fstat(outer, &opened) == 0,
              fstat(STDIN_FILENO, &standardInput) == 0,
              opened.st_rdev == standardInput.st_rdev,
              proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &process, infoSize) == infoSize,
              process.e_tdev == UInt32(bitPattern: opened.st_rdev)
        else {
            Darwin.close(outer)
            return nil
        }

        var mode = termios(), size = winsize()
        guard tcgetattr(outer, &mode) == 0, ioctl(outer, TIOCGWINSZ, &size) == 0 else {
            Darwin.close(outer)
            return nil
        }

        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, &size) == 0,
              let childName = ttyname(slave) else {
            if master >= 0 { Darwin.close(master) }
            if slave >= 0 { Darwin.close(slave) }
            Darwin.close(outer)
            return nil
        }
        var child = stat()
        guard fstat(slave, &child) == 0 else {
            Darwin.close(master)
            Darwin.close(slave)
            Darwin.close(outer)
            return nil
        }

        // The outer end must yield bytes as they are typed. Codex sets its own slave mode after
        // launch, and the original outer settings are restored by `close()` on every exit path.
        var raw = mode
        cfmakeraw(&raw)
        guard tcsetattr(outer, TCSANOW, &raw) == 0,
              codexRelaySetNonBlocking(master), codexRelaySetNonBlocking(outer) else {
            _ = tcsetattr(outer, TCSANOW, &mode)
            Darwin.close(master)
            Darwin.close(slave)
            Darwin.close(outer)
            return nil
        }

        self.outer = outer
        self.master = master
        self.slave = slave
        childDevice = child.st_rdev
        path = String(cString: childName)
        savedOuterMode = mode
        savedWindowSize = size
        startupScreen = CodexStartupScreen(rows: Int(size.ws_row), cols: Int(size.ws_col))
    }

    deinit { close() }

    /// Spawn a child into the relay slave. `SETSID` happens before the file action opens the slave,
    /// which makes it that new session's controlling terminal instead of borrowing the outer one.
    func spawn(_ argv: [String], environment: [String: String]) -> pid_t? {
        guard !didRestore, !didSpawn, slave >= 0, !argv.isEmpty else { return nil }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0,
              posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        let opened = path.withCString {
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, $0, O_RDWR, 0)
        }
        guard opened == 0,
              posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, master) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0
        else { return nil }

        let program = argv[0].contains("/") ? argv[0] : resolveProviderExecutable(argv[0])
        guard let trampoline = Bundle.main.executablePath ?? CommandLine.arguments.first,
              !trampoline.isEmpty else { return nil }
        let trampolineArgs = [trampoline, codexPTYChildCommand, program] + argv.dropFirst()
        var cArgs: [UnsafeMutablePointer<CChar>?] = trampolineArgs.map { strdup($0) }
        cArgs.append(nil)
        var cEnvironment: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        cEnvironment.append(nil)
        defer { for pointer in cArgs + cEnvironment { free(pointer) } }

        let image = codexImageIdentity(of: program)
        let watch = codexImageWatch(entry: program)
        var child: pid_t = 0
        guard posix_spawn(&child, trampoline, &actions, &attributes, cArgs, cEnvironment) == 0 else { return nil }
        Darwin.close(slave)
        slave = -1
        didSpawn = true
        spawnedImage = image
        imageWatch = watch
        return child
    }

    /// Copy available bytes. Passing `false` drains only Codex output: submission uses that during
    /// its short settle pause so human input stays queued in the real terminal and cannot interleave.
    @discardableResult
    func pump(forwardInput: Bool = true, timeout: TimeInterval = 0) -> Bool {
        guard !didRestore, master >= 0, syncWindowSize() else { return false }
        var descriptors = [pollfd(fd: master, events: Int16(POLLIN), revents: 0)]
        if forwardInput { descriptors.append(pollfd(fd: outer, events: Int16(POLLIN), revents: 0)) }
        let milliseconds = max(0, min(Int(timeout * 1_000), Int(Int32.max)))
        let count = poll(&descriptors, nfds_t(descriptors.count), Int32(milliseconds))
        if count < 0 { return errno == EINTR }
        if count == 0 { return true }

        var hungUp = false
        for descriptor in descriptors {
            if descriptor.revents & Int16(POLLNVAL | POLLERR) != 0 { return false }
            guard descriptor.revents & Int16(POLLIN) != 0 else {
                hungUp = hungUp || descriptor.revents & Int16(POLLHUP) != 0
                continue
            }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let received = read(descriptor.fd, &bytes, bytes.count)
            if received == 0 { return false }
            if received < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                return false
            }
            let packet = Array(bytes.prefix(Int(received)))
            if descriptor.fd == master {
                observeCodexOutput(packet)
                guard writeAll(packet, to: STDOUT_FILENO) else { return false }
            } else {
                observeOuterInput(packet)
                guard writeAll(packet, to: master) else { return false }
            }
            hungUp = hungUp || descriptor.revents & Int16(POLLHUP) != 0
        }
        return !hungUp
    }

    /// Forward final child output without reading the outer terminal. A child commonly leaves its
    /// final bytes and `POLLHUP` in one kernel event, so shutdown drains data before restoring it.
    func drainOutput(timeout: TimeInterval = 0.1) {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            guard poll(&descriptor, 1, Int32(remaining * 1_000)) > 0,
                  descriptor.revents & Int16(POLLIN) != 0 else { return }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let received = read(master, &bytes, bytes.count)
            guard received > 0 else { return }
            let packet = Array(bytes.prefix(Int(received)))
            observeCodexOutput(packet)
            guard writeAll(packet, to: STDOUT_FILENO) else { return }
        }
    }

    /// Send one whole prompt. The paste is written before the 400ms settle pause and Return follows
    /// only if the exact child generation still owns this raw foreground terminal. Every write goes
    /// through `permit` (`codexPasteThenReturn`), so the deadline and that ownership are asked before each.
    func submit(_ text: String, child: Int32, startedAt: Int64,
                shouldContinue: () -> Bool = { true },
                permit: FfiWritePermit) -> SessionInputInjection {
        guard shouldContinue() else { return .failed(EINTR, .nothing) }
        guard terminalReady(child: child, startedAt: startedAt), canSend else { return .failed(ENOTTY, .nothing) }
        // Do not read or forward a byte once submission begins. A byte already waiting belongs to
        // the person at this terminal, and the regular relay pump will deliver and classify it on
        // the next loop instead of racing a Tally paste into the same composer.
        guard !inputPending, !outerInputIsReady() else { return .held }
        let bytes = Array(text.utf8)
        let payload = bytes.isEmpty ? [] : sessionInputPasteStart + bytes + sessionInputPasteEnd
        submissionUncertain = true
        let result = codexPasteThenReturn(
            payload: payload, permit: permit,
            paste: CodexMasterSink(master: master, bound: { [self] in terminalReady(child: child, startedAt: startedAt) }),
            enter: CodexMasterSink(master: master, bound: { [self] in
                terminalReady(child: child, startedAt: startedAt) && bracketedPaste
            }), settle: { [self] in
                let deadline = ProcessInfo.processInfo.systemUptime + sessionInputSubmitPause
                while ProcessInfo.processInfo.systemUptime < deadline {
                    guard shouldContinue() else { return false }
                    let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                    guard pump(forwardInput: false, timeout: min(0.05, remaining)) else { return false }
                }
                return shouldContinue()
            })
        // Shut to direct sends while anything this submission wrote is unsettled; `.done` settles it.
        submissionUncertain = !result.sent && result.written != .nothing
        return result
    }

    /// The relay's half of the first-prompt gate (`FfiFirstPromptFacts`, built in CodexSessionInput.swift). `canSend`
    /// leaves out `submissionUncertain` on purpose: a submission sets it for its own duration, and the look
    /// before its Return must not be closed by the very write it is guarding.
    func firstPromptRelayFacts(child: Int32, startedAt: Int64)
        -> (humanInputSeen: Bool, inputPending: Bool, outerInputWaiting: Bool, canSend: Bool, terminalOwned: Bool) {
        (lastHumanInputAt != nil, inputPending, outerInputIsReady(),
         !didRestore && didSpawn && bracketedPaste && master >= 0, terminalReady(child: child, startedAt: startedAt))
    }

    /// The one first prompt of a window with no conversation yet: the paste, the settle pause, one Return, each
    /// write through `permit`. `open(returning)` is asked before every syscall: in full before the first paste
    /// byte, without the screen for the rest of the paste, and in its Return form before the Return, after the
    /// settle pause has read what the child drew meanwhile. A relay already shut to direct sends writes nothing.
    func submitFirstPrompt(_ text: String, child: Int32, startedAt: Int64, permit: FfiWritePermit,
                           shouldContinue: () -> Bool = { true },
                           open: @escaping (_ returning: Bool) -> Bool) -> SessionInputInjection {
        guard shouldContinue() else { return .failed(EINTR, .nothing) }
        guard !submissionUncertain, open(false) else { return .failed(ENOTTY, .nothing) }
        guard !inputPending, !outerInputIsReady() else { return .held }
        let payload = sessionInputPasteStart + Array(text.utf8) + sessionInputPasteEnd
        submissionUncertain = true
        var pasteAsked = false
        let result = codexPasteThenReturn(
            payload: payload, permit: permit,
            paste: CodexMasterSink(master: master, bound: {
                defer { pasteAsked = true }
                return open(pasteAsked)
            }),
            enter: CodexMasterSink(master: master, bound: { open(true) }),
            settle: { [self] in
                let deadline = ProcessInfo.processInfo.systemUptime + sessionInputSubmitPause
                while ProcessInfo.processInfo.systemUptime < deadline {
                    guard shouldContinue() else { return false }
                    let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                    guard pump(forwardInput: false, timeout: min(0.05, remaining)) else { return false }
                }
                return shouldContinue()
            })
        submissionUncertain = !result.sent && result.written != .nothing
        return result
    }

    /// Writes `bytes` to the child exactly as keys, for the startup update menu only (no bracketed
    /// paste: a picker reads keys, not a paste). Refused unless the child still owns this PTY.
    func sendKeys(_ bytes: [UInt8], child: Int32, startedAt: Int64) -> Bool {
        guard !didRestore, didSpawn, master >= 0, terminalReady(child: child, startedAt: startedAt) else { return false }
        return writeAll(bytes, to: master)
    }

    /// `tally interrupt`: ONE Esc into the child's PTY, written once. Everything that could make the key
    /// someone else's is checked again here, at the write: this exact child owns the terminal, no earlier
    /// write left the relay uncertain, no key of a person is half-read or waiting on the outer terminal.
    /// The pinned window is read first and these relay checks last (`codexEscapeBound`), so a key that
    /// arrives while the pin is being read still stops the Esc.
    /// The master is nonblocking and the sink never waits: EAGAIN and a zero write end here as a failure and
    /// are never retried; an EINTR wrote no byte and goes back to the permit's gate (`pinned` is asked inside
    /// every gate, beside the deadline), so a second Esc is never pressed.
    func pressEscape(child: Int32, startedAt: Int64, permit: FfiWritePermit,
                     pinned: @escaping () -> Bool) -> SessionInputInjection {
        guard canSend, terminalReady(child: child, startedAt: startedAt) else { return .failed(ENOTTY, .nothing) }
        guard !inputPending, !outerInputIsReady() else { return .held }
        return pressEscapeThroughPermit(permit, sink: CodexMasterSink(master: master, bound: { [self] in
            codexEscapeBound(pinned: pinned, relay: {
                canSend && terminalReady(child: child, startedAt: startedAt) && !inputPending && !outerInputIsReady()
            })
        }, waits: false))
    }

    /// An uncertain paste or native receipt requires a fresh supervisor, never a second writer.
    func disableDirectSend() { submissionUncertain = true }

    /// This check is intentionally redundant with the caller's state check. A PID alone may have
    /// been reused, and a PTY path alone can describe a sibling tab, so all identities must agree.
    func terminalReady(child: Int32, startedAt: Int64) -> Bool {
        var info = proc_bsdinfo(), mode = termios()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard !didRestore, didSpawn, SessionMonitoring.generation(child) == startedAt,
              proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.e_tdev == UInt32(bitPattern: childDevice),
              tcgetpgrp(master) > 0, tcgetpgrp(master) == getpgid(child),
              tcgetattr(master, &mode) == 0,
              mode.c_lflag & tcflag_t(ICANON | ECHO) == 0 else { return false }
        return true
    }

    /// Restore the real terminal before closing the descriptors. Explicit callers do this on every
    /// signal and child exit path; `deinit` is only a final backstop for tests and early failures.
    func close() {
        guard !didRestore else { return }
        didRestore = true
        _ = tcsetattr(outer, TCSANOW, &savedOuterMode)
        _ = ioctl(outer, TIOCSWINSZ, &savedWindowSize)
        if slave >= 0 { Darwin.close(slave); slave = -1 }
        Darwin.close(master)
        Darwin.close(outer)
    }

    private func syncWindowSize() -> Bool {
        var size = winsize()
        guard ioctl(outer, TIOCGWINSZ, &size) == 0 else { return false }
        if size.ws_row != savedWindowSize.ws_row || size.ws_col != savedWindowSize.ws_col
            || size.ws_xpixel != savedWindowSize.ws_xpixel || size.ws_ypixel != savedWindowSize.ws_ypixel {
            guard ioctl(master, TIOCSWINSZ, &size) == 0 else { return false }
            savedWindowSize = size
            if trackingStartup { startupScreen.resize(rows: Int(size.ws_row), cols: Int(size.ws_col)) }
        }
        return true
    }

    private func observeCodexOutput(_ bytes: [UInt8]) {
        onOutput?(bytes)
        if trackingStartup { startupScreen.observe(bytes) }
        let combined = outputTail + bytes
        let enable = Array("\u{1B}[?2004h".utf8)
        let disable = Array("\u{1B}[?2004l".utf8)
        var cursor = 0
        while cursor < combined.count {
            if combined[cursor...].starts(with: enable) { bracketedPaste = true; cursor += enable.count }
            else if combined[cursor...].starts(with: disable) { bracketedPaste = false; cursor += disable.count }
            else { cursor += 1 }
        }
        outputTail = Array(combined.suffix(16))
    }

    private func observeOuterInput(_ bytes: [UInt8]) {
        if inputClassifier.consume(bytes) { lastHumanInputAt = Date() }
    }

    private func outerInputIsReady() -> Bool {
        var descriptor = pollfd(fd: outer, events: Int16(POLLIN), revents: 0)
        let result = poll(&descriptor, 1, 0)
        return result > 0 && descriptor.revents != 0
    }

    /// For the bytes that answer to no request (the relay's own forwarding and the startup menu keys);
    /// a request's bytes go through `codexPasteThenReturn`.
    private func writeAll(_ bytes: [UInt8], to descriptor: Int32) -> Bool {
        guard !bytes.isEmpty else { return true }
        var written = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { raw -> Int in
                Darwin.write(descriptor, raw.baseAddress!.advanced(by: written), bytes.count - written)
            }
            if count > 0 { written += count; continue }
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                var waiter = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                if remaining > 0, poll(&waiter, 1, Int32(remaining * 1_000)) > 0 { continue }
            }
            return false
        }
        return true
    }
}

private func codexRelaySetNonBlocking(_ descriptor: Int32) -> Bool {
    let flags = fcntl(descriptor, F_GETFL)
    return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
}

let codexPTYChildCommand = "--internal-codex-pty-child"

/// The relay's child-side entry. `posix_spawn` has made this process a session leader and opened
/// the slave; macOS requires this explicit claim before the provider exec inherits the terminal.
@discardableResult
func runCodexPTYChildIfRequested() -> Bool {
    let arguments = CommandLine.arguments
    guard arguments.count >= 3, arguments[1] == codexPTYChildCommand else { return false }
    guard ioctl(STDIN_FILENO, TIOCSCTTY, 0) == 0 else { exit(127) }
    let program = arguments[2]
    guard !program.isEmpty else { exit(127) }
    var argv: [UnsafeMutablePointer<CChar>?] = ([program] + arguments.dropFirst(3)).map { strdup($0) }
    argv.append(nil)
    defer { for pointer in argv { free(pointer) } }
    if program.contains("/") { execv(program, &argv) }
    else { execvp(program, &argv) }
    exit(127)
}
