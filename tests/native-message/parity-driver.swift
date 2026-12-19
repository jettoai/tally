import Darwin
import Foundation

// One native message scenario per run, through the delivery entry points that exist both before and after the
// refusals moved into Rust (deliverClaudeNativeMessage, deliverCodexNativeMessage). tests/run-native-message-parity.sh
// builds this against a reference commit and against the working tree and diffs what each prints and exits with.
// usage: parity-driver <fixture dir> <scenario>
let arguments = CommandLine.arguments
let fixtures = arguments[1]
let scenario = arguments[2]
let session = "00000000-0000-0000-0000-000000000001"

func file(_ name: String) -> MessageBody { .file("\(fixtures)/\(name)") }

/// A listener on `path`: reads one connection to its newline (`read`) or holds it open without reading.
func listener(_ path: String, read: Bool) {
    unlink(path)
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
    listen(server, 4)
    Thread.detachNewThread {
        let connection = accept(server, nil, nil)
        guard connection >= 0 else { return }
        if read {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = Darwin.read(connection, &buffer, buffer.count)
                if count <= 0 || buffer[count - 1] == 10 { break }
            }
        } else {
            sleep(4)
        }
        close(connection)
    }
}

func claude(_ socket: String, _ body: MessageBody, dry: Bool = false, peer: ((pid_t) -> Bool)? = nil) -> Int32 {
    deliverClaudeNativeMessage(socket: socket, session: session, body: body, dryRun: dry, peerAccepted: peer)
}

func codex(_ body: MessageBody, home: String? = nil, dry: Bool = false) -> Int32 {
    deliverCodexNativeMessage(home: home ?? fixtures, thread: session, body: body, dryRun: dry)
}

let live = "\(fixtures)/live.sock"
let big = String(repeating: "A", count: 60_000)
var asked = 0
// A socket is there from the start; a scenario that needs a reader or a gone listener sets its own up.
listener(live, read: false)
let rc: Int32
switch scenario {
case "n04-socket-missing": rc = claude("\(fixtures)/missing.sock", .text("hi"))
case "n05-not-a-socket": rc = claude("\(fixtures)/plain", .text("hi"))
case "n04-before-body": rc = claude("\(fixtures)/missing.sock", .text(" "))
case "n05-before-body": rc = claude("\(fixtures)/plain", .text(" "))
case "n06-over": rc = claude(live, .text(String(repeating: "x", count: 65537)), dry: true)
case "n06-limit": rc = claude(live, .text(String(repeating: "x", count: 65536)), dry: true)
case "n06-multibyte-over": rc = claude(live, .text(String(repeating: "中", count: 21846)), dry: true)
case "n06-multibyte-limit": rc = claude(live, .text(String(repeating: "中", count: 21845)), dry: true)
case "n06-empty": rc = claude(live, .text(""), dry: true)
case "n06-spaces": rc = claude(live, .text(" \n\t "), dry: true)
case "n06-zwsp": rc = claude(live, .text("\u{200B}"), dry: true)
case "n06-nbsp": rc = claude(live, .text("\u{00A0}"), dry: true)
case "n06-nel": rc = claude(live, .text("\u{0085}"), dry: true)
case "n06-feff": rc = claude(live, .text("\u{FEFF}"), dry: true)
case "n06-line-separator": rc = claude(live, .text("\u{2028}\u{2029}"), dry: true)
case "n06-word-joiner": rc = claude(live, .text("\u{2060}"), dry: true)
case "n06-content-between": rc = claude(live, .text("\u{200B}a\u{200B}"), dry: true)
case "n07-missing": rc = claude(live, file("no-such-file"), dry: true)
case "n07-empty": rc = claude(live, file("empty"), dry: true)
case "n07-over": rc = claude(live, file("over"), dry: true)
case "n07-limit": rc = claude(live, file("limit"), dry: true)
case "n07-bad-utf8": rc = claude(live, file("bad-utf8"), dry: true)
case "n07-bom-only": rc = claude(live, file("bom-only"), dry: true)
case "n07-bom-text": rc = claude(live, file("bom-text"), dry: true)
case "n07-zwsp": rc = claude(live, file("zwsp"), dry: true)
case "n07-spaces": rc = claude(live, file("spaces"), dry: true)
case "n07-directory": rc = claude(live, .file(fixtures), dry: true)
case "n07-multibyte-limit": rc = claude(live, file("multibyte-limit"), dry: true)
case "n07-multibyte-over": rc = claude(live, file("multibyte-over"), dry: true)
case "n07-nul-claude": rc = claude(live, file("nul"), dry: true)
case "dry-run-sends-nothing": rc = claude(live, .text("hi"), dry: true)
case "whole-write": listener(live, read: true); rc = claude(live, .text("hi"))
case "n10a-peer-refused-first": listener(live, read: false); rc = claude(live, .text(big), peer: { _ in false })
case "n10b-peer-refused-after-chunk": listener(live, read: false); rc = claude(live, .text(big), peer: { _ in asked += 1; return asked == 1 })
case "n11-connection-refused": rc = claude("\(fixtures)/dead.sock", .text("hi"))
case "n11-peer-accepting-everything-then-closed": listener(live, read: false); rc = claude(live, .text(big), peer: { _ in true })
case "n12-home-missing": rc = codex(.text("hi"), home: "\(fixtures)/no-such-home", dry: true)
case "n12-home-is-a-file": rc = codex(.text("hi"), home: "\(fixtures)/plain", dry: true)
case "n12-before-body": rc = codex(.text(" "), home: "\(fixtures)/no-such-home", dry: true)
case "n13-nul": rc = codex(.text("a\0b"), dry: true)
case "n13-nul-in-file": rc = codex(file("nul"), dry: true)
case "n13-after-body": rc = codex(.text("\u{200B}"), dry: true)
case "n06-codex": rc = codex(.text(String(repeating: "x", count: 65537)), dry: true)
case "n07-codex": rc = codex(file("bad-utf8"), dry: true)
case "codex-dry-run": rc = codex(.text("hi"), dry: true)
case "n15-spawn-fails": rc = codex(.text("hi"))
case "codex-exit-code": rc = codex(.text("hi"))
default:
    fputs("unknown scenario \(scenario)\n", stderr)
    rc = 99
}
exit(rc)
