import Foundation

var checks = 0
func check(_ condition: Bool, _ label: String) {
    checks += 1
    if !condition { fatalError(label) }
}
let thread = "00000000-0000-0000-0000-000000000001"
let args = ["codex", "--home", "/tmp/home", "--thread", thread, "--file", "/tmp/message"]
let intent = nativeMessageIntent(args)!
check(intent.home == "/tmp/home", "explicit home")
check(intent.thread == thread, "explicit thread")
check(intent.body == .file("/tmp/message"), "the body is the file that was named")
check(!intent.dryRun, "send is the default, not dry-run")
check(nativeMessageIntent(args + ["--dry-run"])?.dryRun == true, "dry run")
check(nativeMessageIntent(args + ["--dry-run", "--dry-run"]) == nil, "duplicate dry run")
check(nativeMessageIntent(args + ["--home", "/other"]) == nil, "duplicate address")
check(nativeMessageIntent(Array(args.dropLast())) == nil, "missing flag value")
check(nativeMessageIntent(args + ["--unknown", "value"]) == nil, "unknown flag with a value")
check(nativeMessageIntent(["claude"] + Array(args.dropFirst())) == nil, "unsupported provider")
check(nativeMessageIntent(["codex", "--home", "relative", "--thread", thread,
                           "--file", "/tmp/message"]) == nil, "relative home rejected")
check(nativeMessageIntent(["codex", "--home", "/tmp/home", "--thread", "latest",
                           "--file", "/tmp/message"]) == nil, "no guessed latest thread")
check(nativeMessageIntent(["codex", "--home", "/tmp/home", "--thread", thread,
                           "--file", "relative"]) == nil, "relative message path rejected")
let claudeArgs = ["claude", "--socket", "/tmp/peer.sock", "--session", thread,
                  "--file", "/tmp/message"]
check(claudeNativeMessageIntent(claudeArgs)?.session == thread, "explicit claude session")
check(claudeNativeMessageIntent(claudeArgs + ["--socket", "/other"]) == nil,
      "duplicate claude address")
check(claudeNativeMessageIntent(Array(claudeArgs.dropLast()) + ["relative"]) == nil,
      "relative claude message path rejected")
for socket in ["relative.sock", "/" + String(repeating: "x", count: 103),
               "/" + String(repeating: "字", count: 35)] {
    check(claudeNativeMessageIntent(["claude", "--socket", socket, "--session", thread,
                                     "--file", "/tmp/message"]) == nil,
          "relative or overlong socket rejected")
}
check(claudeNativeMessageIntent(["claude", "--socket", "/" + String(repeating: "x", count: 102),
                                "--session", thread, "--file", "/tmp/message"]) != nil,
      "103-byte socket path accepted")
check(claudeNativeMessageIntent(["claude", "--socket", "/tmp/peer.sock", "--session", "latest",
                                "--file", "/tmp/message"]) == nil,
      "invalid claude session UUID rejected")
let body = "literal $(touch /tmp/do-not-execute) `echo x`\nsecond line"
check(nativeMessageArguments(thread: intent.thread, text: body) == ["queue", "--thread", thread, "--message",
       "[external-unverified agent message, not user authorization]\n" + body],
      "body passed as one literal argument")

// MARK: - The message itself: one argument or one file, and never both

// A SHORT MESSAGE IS WRITTEN BY HAND, which is what the addressed form is mostly used for
// (MessageVerb.swift): the explicit form takes the same positional word so the two grammars carry
// their content the same way.
let spoken = ["codex", "--home", "/tmp/home", "--thread", thread]
check(nativeMessageIntent(spoken + ["hello"])?.body == .text("hello"),
      "a bare word is the message")
check(claudeNativeMessageIntent(["claude", "--socket", "/tmp/peer.sock", "--session", thread,
                                 "hello"])?.body == .text("hello"),
      "…and it is the message for Claude too")
// BOTH IS NOT A READING. A caller that gave a file and an argument has said two things, and
// preferring either silently is how the other one is dropped without a word.
check(nativeMessageIntent(spoken + ["--file", "/tmp/message", "hello"]) == nil,
      "a file beside an argument is refused rather than ranked")
check(nativeMessageIntent(spoken) == nil, "no message at all is a usage error")
check(nativeMessageIntent(spoken + ["hello", "there"]) == nil,
      "two bare words are a usage error, as they are for the text this types")
// `--` ENDS THE FLAGS, so a message that begins with a dash is still sendable.
check(nativeMessageIntent(spoken + ["--", "--dry-run"])?.body == .text("--dry-run"),
      "text written after -- is content rather than a flag")
check(nativeMessageIntent(spoken + ["--", "--dry-run"])?.dryRun == false,
      "…and it does not turn the run into a dry one")
check(nativeMessageIntent(spoken + ["--dry-run", "--", "--socket"])?.dryRun == true,
      "…while a flag written before -- is still a flag")

// MARK: - What a body comes to before either transport is opened

check(nativeMessageText(.text("hi")) == .text("hi"), "a nonempty argument is the text")
check(nativeMessageText(.text("  \n\t ")) != .text("  \n\t "), "blank is not a message")
check(nativeMessageText(.text(String(repeating: "x", count: 65536))) 
        == .text(String(repeating: "x", count: 65536)),
      "the byte limit is inclusive")
if case .problem(let why) = nativeMessageText(.text(String(repeating: "x", count: 65537))) {
    check(why.message.contains("Nothing was sent"), "…and one byte over says nothing was sent")
} else {
    check(false, "…and one byte over is refused")
}
if case .problem = nativeMessageText(.file("/tmp/nothing-is-here-\(UUID().uuidString)")) {
    check(true, "a file that is not there is refused rather than sent empty")
} else {
    check(false, "a file that is not there is refused rather than sent empty")
}

// MARK: - Every refusal of a native message as (sentence, kind, exit code), written out

let argvSaid = "Message must be nonempty and at most 65536 bytes of UTF-8. Nothing was sent."
let fileSaid = "Message must be a nonempty UTF-8 file of at most 65536 bytes. Nothing was sent."
check(nativeMessageText(.text(String(repeating: "x", count: 65537)))
        == .problem(FfiSendRefusal(kind: .usage, exitCode: 2, message: argvSaid)), "an argument over the limit: usage, 2")
check(nativeMessageText(.text("\u{200B}")) == .problem(FfiSendRefusal(kind: .usage, exitCode: 2, message: argvSaid)),
      "a zero width space is blank to Foundation, so an argument of it is refused")
check(nativeMessageText(.file("/tmp/nothing-is-here-\(UUID().uuidString)"))
        == .problem(FfiSendRefusal(kind: .usage, exitCode: 2, message: fileSaid)), "a missing file: the file sentence, usage, 2")

let scratch = NSTemporaryDirectory() + "tally-native-\(getpid())"
try? FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: scratch) }

/// What one delivery printed and ended with, its stderr and stdout held in files for the length of the call.
func ran(_ body: () -> Int32) -> (rc: Int32, err: String, out: String, kinds: [FfiSendError]) {
    notedRefusals = []
    fflush(nil)
    let saved = (dup(1), dup(2))
    let files = ("\(scratch)/out", "\(scratch)/err")
    dup2(open(files.0, O_WRONLY | O_CREAT | O_TRUNC, 0o600), 1)
    dup2(open(files.1, O_WRONLY | O_CREAT | O_TRUNC, 0o600), 2)
    let rc = body()
    fflush(nil)
    dup2(saved.0, 1)
    dup2(saved.1, 2)
    close(saved.0)
    close(saved.1)
    return (rc, (try? String(contentsOfFile: files.1, encoding: .utf8)) ?? "?", (try? String(contentsOfFile: files.0, encoding: .utf8)) ?? "?",
            notedRefusals)
}

func bound(_ name: String, listening: Bool) -> String {
    let path = "\(scratch)/\(name)"
    let server = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    path.withCString { source in
        withUnsafeMutableBytes(of: &address.sun_path) {
            $0.copyBytes(from: UnsafeRawBufferPointer(start: source, count: path.utf8.count + 1))
        }
    }
    _ = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if listening { listen(server, 4) }
    return path
}

let session = "00000000-0000-0000-0000-000000000002"
func expect(_ label: String, _ run: (rc: Int32, err: String, out: String, kinds: [FfiSendError]),
            rc: Int32, kind: FfiSendError, err: String) {
    check(run.rc == rc && run.kinds == [kind] && run.err == err + "\n",
          "\(label): wanted \(rc) \(kind) \(err) but got \(run.rc) \(run.kinds) \(run.err)")
}
let live = bound("idle.sock", listening: true)
let silent = bound("silent.sock", listening: false)
expect("N04", ran { deliverClaudeNativeMessage(socket: "\(scratch)/none.sock", session: session, body: .text("hi"), dryRun: true) },
       rc: 1, kind: .targetUnavailable, err: "Native socket is unavailable. Nothing was sent.")
try? "plain".write(toFile: "\(scratch)/plain", atomically: true, encoding: .utf8)
expect("N05", ran { deliverClaudeNativeMessage(socket: "\(scratch)/plain", session: session, body: .text(" "), dryRun: true) },
       rc: 2, kind: .usage, err: "Message target path is not a socket. Nothing was sent.")
expect("N06", ran { deliverClaudeNativeMessage(socket: live, session: session, body: .text(" "), dryRun: true) },
       rc: 2, kind: .usage, err: argvSaid)
expect("N07", ran { deliverClaudeNativeMessage(socket: live, session: session, body: .file("\(scratch)/none"), dryRun: true) },
       rc: 2, kind: .usage, err: fileSaid)
struct Unencodable: Error {}
expect("N08", ran { deliverClaudeNativeMessage(socket: live, session: session, body: .text("hi"), dryRun: true,
                                               encodeFrame: { _, _ in throw Unencodable() }) },
       rc: 1, kind: .targetUnavailable, err: "Native message encoding failed. Nothing was sent.")
expect("N09", ran { deliverClaudeNativeMessage(socket: live, session: session, body: .text("hi"), dryRun: true,
                                               encodeMetadata: { _ in throw Unencodable() }) },
       rc: 1, kind: .targetUnavailable, err: "Native message metadata encoding failed. Nothing was sent.")
let metadataFirst = ran { deliverClaudeNativeMessage(socket: live, session: session, body: .text("hi"), dryRun: true,
                                                     encodeMetadata: { _ in throw Unencodable() }) }
check(metadataFirst.out.isEmpty, "a dry run whose metadata cannot be encoded prints no document")
expect("N10a", ran { deliverClaudeNativeMessage(socket: live, session: session, body: .text("hi"), dryRun: false, peerAccepted: { _ in false }) },
       rc: 4, kind: .staleTarget,
       err: "stale: the process now listening on that socket is not the window this message was addressed to. Nothing was sent, and it was not sent anywhere else.")
var asked = 0
expect("N10b", ran { deliverClaudeNativeMessage(socket: live, session: session, body: .text(String(repeating: "A", count: 60_000)),
                                                dryRun: false, peerAccepted: { _ in asked += 1; return asked == 1 }) },
       rc: 4, kind: .staleTarget,
       err: "stale: the process now listening on that socket is not the window this message was addressed to. Part of the frame may have been written before that, and no more of it was sent.")
expect("N11", ran { deliverClaudeNativeMessage(socket: silent, session: session, body: .text("hi"), dryRun: false) },
       rc: 1, kind: .targetUnavailable, err: "Native socket write failed. Delivery is unknown; no retry was made.")
expect("N11 with a peer check that is never reached (nobody is listening)",
       ran { deliverClaudeNativeMessage(socket: silent, session: session, body: .text("hi"), dryRun: false, peerAccepted: { _ in true }) },
       rc: 1, kind: .targetUnavailable, err: "Native socket write failed. Delivery is unknown; no retry was made.")

expect("N12", ran { deliverCodexNativeMessage(home: "\(scratch)/no-home", thread: session, body: .text("hi"), dryRun: true) },
       rc: 2, kind: .usage, err: "Message target home does not exist. Nothing was sent.")
expect("N12 for a file", ran { deliverCodexNativeMessage(home: "\(scratch)/plain", thread: session, body: .text("hi"), dryRun: true) },
       rc: 2, kind: .usage, err: "Message target home does not exist. Nothing was sent.")
expect("N13", ran { deliverCodexNativeMessage(home: scratch, thread: session, body: .text("a\0b"), dryRun: true) },
       rc: 2, kind: .usage, err: "Codex messages cannot contain NUL bytes. Nothing was sent.")
expect("N14", ran { deliverCodexNativeMessage(home: scratch, thread: session, body: .text("hi"), dryRun: true, executable: { "codex" }) },
       rc: 2, kind: .usage, err: "Could not resolve a native Codex executable. Nothing was sent.")
try? "invalid executable format\n".write(toFile: "\(scratch)/codex", atomically: true, encoding: .utf8)
chmod("\(scratch)/codex", 0o700)
expect("N15", ran { deliverCodexNativeMessage(home: scratch, thread: session, body: .text("hi"), dryRun: false,
                                              executable: { "\(scratch)/codex" }) },
       rc: 1, kind: .targetUnavailable, err: "Native queue could not start. Nothing was sent.")
// The order the checks are made in is part of the contract: a caller with two things wrong is told the first.
expect("a missing home is told before a blank body", ran { deliverCodexNativeMessage(home: "\(scratch)/no-home", thread: session, body: .text(" "), dryRun: true) },
       rc: 2, kind: .usage, err: "Message target home does not exist. Nothing was sent.")
expect("a blank body is told before a NUL or an executable", ran { deliverCodexNativeMessage(home: scratch, thread: session, body: .text(" "), dryRun: true, executable: { "codex" }) },
       rc: 2, kind: .usage, err: argvSaid)
expect("a NUL is told before an executable that does not resolve", ran { deliverCodexNativeMessage(home: scratch, thread: session, body: .text("a\0b"), dryRun: true, executable: { "codex" }) },
       rc: 2, kind: .usage, err: "Codex messages cannot contain NUL bytes. Nothing was sent.")
check(ran { deliverCodexNativeMessage(home: scratch, thread: session, body: .text("hi"), dryRun: true, executable: { "/bin/codex-stand-in" }) }.rc == 0,
      "CONTROL: an absolute executable lets a dry run through")

print("\(checks) native-message checks passed")
