import SwiftUI

/// Debug-only capture flags for this pane (Dev build or demo data only, like `-TallyChipPhase`), so
/// the header's states can be photographed without touching the real integrations or synthesizing
/// input: `-TallyDemoIntegrations missing:N|missing:A-B|installed` reports the first N entries (or
/// entries A through B) as not installed (header only, the rows keep their real state) and unlocks the Dev build's greyed controls;
/// `-TallyIntegrationsConfirm YES` opens the Remove all question; `-TallyIntegrationsTip install|remove`
/// holds that button's hover callout open. Release builds compile all of it to the plain values.
enum IntegrationsCapture {
    #if DEBUG
    private static func value(_ key: String) -> String? {
        guard DemoUsage.isActive || BuildVariant.isDev else { return nil }
        return UserDefaults.standard.string(forKey: key)?.lowercased()
    }
    static var simulating: Bool { value("TallyDemoIntegrations") != nil }
    static var confirm: Bool { value("TallyIntegrationsConfirm") == "yes" }
    static var tip: String? { value("TallyIntegrationsTip") }
    /// `-TallyCLIInstallPreview cancelled|failed|foreign|remove-failed`: that failure banner on the
    /// page at once, no administrator prompt (B-3748).
    static var cliInstallPreview: String? {
        value("TallyCLIInstallPreview").flatMap(IntegrationsStore.cliInstallPreviewMessage)
    }

    /// `-TallyCLINeedsAdmin YES`: the Command line tool row reads not installed and the page says
    /// the password window is coming, whatever this Mac has (B-4195).
    static var cliNeedsAdministrator: Bool? { value("TallyCLINeedsAdmin").map { $0 == "yes" } }
    static func cliToolStatus(_ real: IntegrationsStore.Status) -> IntegrationsStore.Status {
        cliNeedsAdministrator == true ? .notInstalled : real
    }

    /// `-TallyShowNotInInstallAll YES`: the two rows Install all leaves out show their "Not part of
    /// Install all" line as on a Mac where neither is installed (B-4196). The Shared harness row
    /// appears and reads not installed; the Harness tools row keeps its real badge.
    static var showNotInInstallAll: Bool { value("TallyShowNotInInstallAll") == "yes" }
    static func sharedHarnessStatus(_ real: IntegrationsStore.Status?) -> IntegrationsStore.Status? {
        showNotInInstallAll ? .notInstalled : real
    }

    /// `-TallyShowNoAccountNote YES`: the Codex and Claude rows read not installed with their "Install
    /// all skips this row" line, and the hover says so, whatever accounts this Mac has (B-4196).
    static var showNoAccountNote: Bool { value("TallyShowNoAccountNote") == "yes" }
    static func noAccount(real: @autoclosure () -> Bool) -> Bool { showNoAccountNote || real() }
    static func skippedStatus(_ real: IntegrationsStore.Status) -> IntegrationsStore.Status {
        showNoAccountNote ? .notInstalled : real
    }

    static func statuses(_ real: [IntegrationsStore.Status]) -> [IntegrationsStore.Status] {
        guard let raw = value("TallyDemoIntegrations") else { return real }
        let bounds = raw.hasPrefix("missing:") ? raw.dropFirst(8).split(separator: "-").compactMap { Int($0) } : []
        let (from, to) = bounds.count == 2 ? (bounds[0], bounds[1]) : (0, (bounds.first ?? 0) - 1)
        return real.indices.map { $0 >= from && $0 <= to ? .notInstalled : .installed }
    }

    /// `-TallyIntegrationsErrorPreview noHomes|homesChanged|harnessFailure`: the page's banner for a Codex install on a
    /// Mac with no Codex account home, or the Harness row's "Account homes changed." line, each through
    /// the app's translation and without pressing anything (B-4764).
    static var errorPreview: String? {
        value("TallyIntegrationsErrorPreview") == "nohomes"
            ? IntegrationsErrorText.codexHook(CodexSessionHooks.Failure(.noHomes)) : nil
    }
    /// `harnessFailure` (B-4796): a removal that stopped on a skill the user edited, sentence plus cause.
    static var harnessChangesPreview: String? {
        switch value("TallyIntegrationsErrorPreview") {
        case "homeschanged": return IntegrationsErrorText.harnessChange(HarnessTools.homesChanged)
        case "harnessfailure":
            return IntegrationsErrorText.harnessInstall(HarnessInstallFailure(.removalIncomplete, causes: [
                HarnessInstallFailure(.skillModified, ["~/.claude/skills/tally-harness/SKILL.md"])]))
        default: return nil
        }
    }
    #else
    static var simulating: Bool { false }
    static var confirm: Bool { false }
    static var tip: String? { nil }
    static var cliInstallPreview: String? { nil }
    static var errorPreview: String? { nil }
    static var harnessChangesPreview: String? { nil }
    static var showNotInInstallAll: Bool { false }
    static var showNoAccountNote: Bool { false }
    static func noAccount(real: @autoclosure () -> Bool) -> Bool { real() }
    static func skippedStatus(_ real: IntegrationsStore.Status) -> IntegrationsStore.Status { real }
    static func sharedHarnessStatus(_ real: IntegrationsStore.Status?) -> IntegrationsStore.Status? { real }
    static var cliNeedsAdministrator: Bool? { nil }
    static func cliToolStatus(_ real: IntegrationsStore.Status) -> IntegrationsStore.Status { real }
    static func statuses(_ real: [IntegrationsStore.Status]) -> [IntegrationsStore.Status] { real }
    #endif
}
