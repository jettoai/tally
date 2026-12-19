import Foundation

/// Whether Tally presses "Copy to <account> and continue" in Claude Code's ownership dialog after it
/// moves a conversation onto another account (TallyCLI/SessionOwnerDialogDrive.swift is the
/// contract). On by default, but nothing is pressed until the one-time notice has been shown
/// (`mayPress`). Both targets compile this file: the app writes the switch, the supervisor reads it,
/// through `~/.tally/owner-copy/settings.json`.
struct OwnerCopySettings: Codable, Equatable {
    var autoCopy = true
    /// Whether the one-time notice was shown (the app says it on a launch, OwnerCopyNotice).
    var noticeShown = false

    /// What the supervisor reads: on AND told. A machine with no file is on but has not been told,
    /// so it is not pressed for before somebody has read what a copy shares.
    var mayPress: Bool { autoCopy && noticeShown }
    /// What the app reads at launch: on, and not yet told. An explicit `autoCopy: false` is respected.
    var needsNotice: Bool { autoCopy && !noticeShown }
}

extension OwnerCopySettings {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        autoCopy = try container.decodeIfPresent(Bool.self, forKey: .autoCopy) ?? true
        noticeShown = try container.decodeIfPresent(Bool.self, forKey: .noticeShown) ?? false
    }
}

let ownerCopySettingsURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".tally/owner-copy/settings.json")

/// The settings, or the defaults (on, not yet told) when the file is missing or unreadable.
func readOwnerCopySettings(url: URL = ownerCopySettingsURL) -> OwnerCopySettings {
    guard let data = try? Data(contentsOf: url),
          let settings = try? JSONDecoder().decode(OwnerCopySettings.self, from: data)
    else { return OwnerCopySettings() }
    return settings
}

func writeOwnerCopySettings(_ settings: OwnerCopySettings, url: URL = ownerCopySettingsURL) {
    guard let data = try? JSONEncoder().encode(settings) else { return }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
}
