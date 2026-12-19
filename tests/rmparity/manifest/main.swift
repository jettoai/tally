import Foundation

// Swift side of the manifest mode of tests/run-rmparity-tests.sh, compiled together with the
// source closure of tests/run-integrations-tests.sh so that it calls the real
// IntegrationsStore.writeManifest (the function behind recordManifest).
//   manifest-oracle <existing|-> <component> <now-epoch> <version> <out> <set|nil> [path ...]
// The existing file ("-" for none) is copied to <out>, then writeManifest edits <out> in place.
let args = CommandLine.arguments
guard args.count >= 7, args[6] == "set" || args[6] == "nil", let epoch = TimeInterval(args[3]) else { exit(2) }
let out = URL(fileURLWithPath: args[5])
try? FileManager.default.removeItem(at: out)
if args[1] != "-" {
    do { try FileManager.default.copyItem(at: URL(fileURLWithPath: args[1]), to: out) } catch { exit(2) }
}
IntegrationsStore.writeManifest(args[2], paths: args[6] == "set" ? Array(args[7...]) : nil, to: out,
                                now: Date(timeIntervalSince1970: epoch), version: args[4])
// writeManifest swallows its own errors; a missing output is how a refusal shows.
exit(FileManager.default.fileExists(atPath: out.path) ? 0 : 7)
