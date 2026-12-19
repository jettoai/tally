import Foundation

// Dispatch after the host has decided what happened. A hook's exit status can never
// grant a permission, choose a session, or affect the supervisor's decision.
func emitAutomationEvent(_ kind: String, fields: [String: String]) {
    let home = FileManager.default.homeDirectoryForCurrentUser
    guard ProcessInfo.processInfo.environment["TALLY_HOOK_ACTIVE"] == nil,
          FileManager.default.fileExists(atPath: home.appendingPathComponent(".tally/hooks.json").path),
          let exe = Bundle.main.executableURL, exe.lastPathComponent == "tally",
          let data = try? JSONEncoder().encode(fields), data.count <= 4096 else { return }
    let helper = Process()
    helper.executableURL = exe
    helper.arguments = ["__deliver-local-event", kind]
    // Foundation resolves the login home independently of HOME on macOS.
    helper.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "CFFIXED_USER_HOME": home.path,
                          "TALLY_LOCAL_EVENT": data.base64EncodedString()]
    helper.currentDirectoryURL = home
    helper.standardInput = FileHandle.nullDevice
    helper.standardOutput = FileHandle.nullDevice
    helper.standardError = FileHandle.nullDevice
    try? helper.run()
}

func deliverLocalEvent(_ kind: String) -> Int32 {
    guard let raw = ProcessInfo.processInfo.environment["TALLY_LOCAL_EVENT"], raw.utf8.count <= 5500,
          let data = Data(base64Encoded: raw),
          let fields = try? JSONDecoder().decode([String: String].self, from: data) else { return 2 }
    return automationDeliver(home: FileManager.default.homeDirectoryForCurrentUser.path,
                             kind: kind, fields: fields) ? 0 : 1
}
