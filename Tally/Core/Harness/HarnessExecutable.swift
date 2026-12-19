import Foundation

/// The helper a hook registration names. argv[0] is not used: a bare `tally` found on PATH
/// resolves against the working directory, and on a case-insensitive volume that can be a
/// checkout folder named `Tally`. Which helper counts, and whether a registration's program can
/// start, are Rust's answers (sys/src/hook_entry.rs); this reads the binary's own path and shapes
/// the JSON fields the health report already has.
enum HarnessExecutable {
    /// This process's own binary. Inside the app bundle the Swift CLI sits behind the stable entry
    /// Contents/Helpers/tally, which is preferred when it is a valid helper.
    static func current() throws -> String {
        guard let raw = Bundle.main.executablePath ?? CommandLine.arguments.first,
              let chosen = harnessChooseExecutable(raw: raw) else {
            throw HarnessInstallFailure(.commandLineToolMissing)
        }
        return chosen
    }

    /// The canonical path when `path` is absolute and names an existing regular file with an
    /// execute bit. Directories, missing paths, and broken links are rejected.
    static func validate(_ path: String) throws -> String {
        guard let valid = harnessValidateExecutable(path: path) else { throw HarnessInstallFailure(.commandLineToolMissing) }
        return valid
    }

    /// "ok", "missing", "not-regular-file", "not-executable", or "unparsed" for a command that names no program.
    static func health(ofCommand command: String) -> String {
        harnessCommandHealth(command: command, marker: HarnessInventory.commandMarker)
    }

    /// Whether every registration starts a runnable helper. `problem` is the first failure found.
    static func entryHealth(_ registrations: [HarnessRegistration]) -> [String: Any] {
        let h = harnessEntryHealth(commands: registrations.map(\.command), marker: HarnessInventory.commandMarker)
        var result: [String: Any] = ["state": h.ok ? "ok" : "broken", "executables": h.executables,
                                     "brokenRegistrations": Int(h.broken)]
        if let problem = h.problem { result["problem"] = problem }
        return result
    }
}
