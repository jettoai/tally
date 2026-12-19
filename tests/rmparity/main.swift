import Foundation

// Swift side of tests/run-rmparity-tests.sh:
//   oracle foundation <A|B|C> <value> <out>
//   oracle claudejson <original> <target> <out>
// Writes what claudeJSONData produces for the target object laid out like the original file.
// Exit 7 means the value could not be written; the Rust parity_probe uses the same code.
let args = CommandLine.arguments
if args.count == 5, args[1] == "foundation" {
    // oracle foundation <A|B|C> <value.json> <out>: the value written the way the app writes its
    // own JSON files.
    //   A  JSONSerialization [.prettyPrinted, .sortedKeys]  (.claude.json, Codex hooks.json, manifest.json)
    //   B  JSONSerialization [.sortedKeys, .withoutEscapingSlashes]  (HarnessIO.json)
    //   C  JSONEncoder [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]  (HarnessIO.encode)
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[3])),
          let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { exit(2) }
    do {
        let out: Data
        switch args[2] {
        case "A": out = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        case "B": out = try JSONSerialization.data(withJSONObject: value,
                                                   options: [.sortedKeys, .withoutEscapingSlashes])
        case "C":
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            out = try encoder.encode(AnyJSON(value))
        default: exit(2)
        }
        try out.write(to: URL(fileURLWithPath: args[4]))
    } catch {
        exit(7)
    }
    exit(0)
}
guard args.count == 5, args[1] == "claudejson" else { exit(2) }
let original = try? Data(contentsOf: URL(fileURLWithPath: args[2]))
guard let targetData = try? Data(contentsOf: URL(fileURLWithPath: args[3])),
      let target = (try? JSONSerialization.jsonObject(with: targetData)) as? [String: Any]
else { exit(2) }
do {
    try claudeJSONData(target, replacing: original).write(to: URL(fileURLWithPath: args[4]))
} catch {
    exit(7)
}
