import Foundation

/// The app's translation of errors the shared core raises in English. `CodexSessionHooks` and
/// `HarnessTools` are compiled into the CLI as well, where `L()` does not exist and the English
/// text is the output, so the translation happens here, at the edge where the app shows it.
enum IntegrationsErrorText {
    /// Exhaustive on purpose: a new `Failure.Kind` does not compile until it has a catalog entry.
    static func codexHook(_ error: Error) -> String {
        guard let failure = error as? CodexSessionHooks.Failure else { return error.localizedDescription }
        switch failure.kind {
        case .invalidDocument: return L("Invalid Codex hooks document.")
        case .invalidHooksObject: return L("Invalid Codex hooks object.")
        case .previousInstallPresent:
            return L("Remove the previous Codex session status installation before reinstalling.")
        case .noHomes: return L("No Codex account homes were found.")
        case .invalidEvent: return L("Invalid Codex hook event.")
        case .unownedMatch: return L("A matching hook exists without a Tally ownership receipt.")
        case .changedDuringInstall: return L("Codex hooks changed during installation. Remove and retry.")
        case .invalidEventRemovalPending: return L("Invalid Codex hook event; removal remains pending.")
        case .cannotLock: return L("Cannot lock Codex session status installation.")
        }
    }

    /// One entry of the Harness tools status `changes`: two fixed sentences, otherwise a file path
    /// that is shown as it is.
    static func harnessChange(_ change: String) -> String {
        switch change {
        case HarnessTools.homesChanged: return L("Account homes changed.")
        case HarnessTools.pathsChanged: return L("Installation paths changed.")
        default: return change
        }
    }

    /// B-4796: what the Harness row shows when an install or removal fails. The sentence is translated
    /// and the paths or underlying errors inside it are shown as they are; an error from anywhere else
    /// passes through as it is.
    static func harnessInstall(_ error: Error) -> String {
        guard let failure = error as? HarnessInstallFailure else { return error.localizedDescription }
        let sentence: String
        switch failure.kind {
        case .commandLineToolMissing: sentence = L("Install the Tally command line tool first.")
        case .gitVisiblePaths: sentence = L("Review these git-visible paths, then use --confirm-git-visible with install:")
        case .driftReview:
            sentence = L("Review the drift. Use migrate for individual retirements; replacement definitions require removal, installation, and native trust review.")
        case .selectionDiffers:
            sentence = L("Selection differs from the existing installation. Use migrate to retire entries; adding selections requires removal and installation.")
        case .changedSincePreview: sentence = L("Source or target changed since preview. Inspect the new plan.")
        case .invalidTargetHooksObject: sentence = L("Invalid target hooks object.")
        case .invalidTargetHookEvent: sentence = L("Invalid target hook event.")
        case .instructionsNotOwnable: sentence = L("Existing AGENTS.md is not UTF-8 or has unowned Tally markers.")
        case .skillAlreadyExists: sentence = L("A different tally-harness skill already exists.")
        case .targetChangedBeforeInstall: sentence = L("Target changed before installation.")
        case .skillTargetChanged: sentence = L("Skill target changed during installation.")
        case .installationIncomplete: sentence = L("Installation is incomplete. Run Remove to undo recorded changes. %@")
        case .skillLinkChanged: sentence = L("Skill link changed; preserved %@")
        case .removalIncomplete: sentence = L("Removal is incomplete; receipt retained.")
        case .backupMismatch: sentence = L("Backup fingerprint mismatch.")
        case .productSkillModified: sentence = L("Modified product skill was preserved: %@")
        case .instructionsNoLongerUTF8: sentence = L("AGENTS.md is no longer UTF-8.")
        case .instructionBlockModified: sentence = L("Modified instruction block was preserved: %@")
        case .hookStructureChanged: sentence = L("Hook structure changed; preserved %@")
        case .hookGroupStructureChanged: sentence = L("Hook group structure changed.")
        case .tallyHookModified: sentence = L("Modified Tally hook was preserved: %@")
        case .homesNotAbsolute: sentence = L("Both providers need explicit absolute home paths.")
        case .invalidToolsReceipt: sentence = L("Invalid tools installation receipt.")
        case .toolsAlreadyInstalled: sentence = L("Remove the previous tools installation before installing it again.")
        case .skillOccupied: sentence = L("A different or unowned skill occupies %@")
        case .sharedConfigurationFile: sentence = L("Claude and Codex cannot share the same native configuration file.")
        case .invalidNativeHooksObject: sentence = L("Invalid native hooks object.")
        case .invalidNativeHookEvent: sentence = L("Invalid native hook event.")
        case .installationTargetChanged: sentence = L("Installation target changed.")
        case .toolsConfigurationMismatch:
            sentence = L("Requested tools configuration does not match the installation receipt. Inspect tools status before removing it.")
        case .skillModified: sentence = L("Modified skill was preserved: %@")
        }
        return failure.render(sentence, describingCause: harnessInstall)
    }
}
