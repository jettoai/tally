import AppKit
import SwiftUI

/// "Continue on the new account": whether Tally presses Copy in Claude Code's ownership dialog after
/// it moves a conversation onto another account (TallyCLI/SessionOwnerDialogDrive.swift). On by
/// default, but the supervisor waits for the one-time notice (`OwnerCopyNotice`, said on a launch);
/// turning it back on after an explicit off before that notice was said asks through the same text.
struct SettingsOwnerCopyRow: View {
    @State private var settings = readOwnerCopySettings()
    @State private var confirming = false

    var body: some View {
        SettingsRow(
            title: L("Continue on the new account"),
            subtitle: L("Answers Claude Code's account check after Tally moves a session."),
            icon: "doc.on.doc",
            info: L("When Tally moves a conversation to another account, Claude Code can stop it and ask which account it belongs to. With this on, Tally picks \"Copy to <account> and continue\" for you, only for moves Tally made in the last two minutes.")) {
            Toggle(isOn: Binding(get: { settings.autoCopy }, set: { on in
                if on && !settings.noticeShown { confirming = true } else { save(on) }
            })) { EmptyView() }
            .labelsHidden()
            .toggleStyle(.switch)
        }
        .alert(L("Copy conversations when Tally moves them?"), isPresented: $confirming) {
            Button(L("Turn on")) {
                settings.noticeShown = true
                save(true)
            }
            Button(L("Cancel"), role: .cancel) {}
                .keyboardShortcut(.cancelAction)
        } message: {
            Text(L("When Tally moves a conversation to another account, it will press \"Copy to <account> and continue\" in Claude Code's confirmation for you. The conversation's history and the files Claude read are copied to that account; if the two accounts belong to different organizations, that shares them with the other organization. Every move leaves one more full copy of the conversation."))
        }
    }

    private func save(_ on: Bool) {
        settings.autoCopy = on
        writeOwnerCopySettings(settings)
    }
}

/// The one-time notice a machine gets before Tally may press Copy for it (`OwnerCopySettings.mayPress`):
/// said on a launch when the switch is on and the notice has not been. "Turn off" also writes
/// `autoCopy = false`, so the answer sticks; closing it any other way cannot happen (a modal alert).
@MainActor
enum OwnerCopyNotice {
    static func showIfNeeded() {
        var settings = readOwnerCopySettings()
        guard settings.needsNotice else { return }
        settings.autoCopy = ask()
        settings.noticeShown = true
        writeOwnerCopySettings(settings)
    }

    /// `-TallyOwnerCopyNoticePreview YES` (Dev build or demo data only): the same notice, so it can be
    /// photographed on a Mac that has already answered it. The answer is thrown away: nothing is read
    /// or written.
    static func showPreviewIfRequested() {
        guard DemoUsage.isActive || BuildVariant.isDev,
              CaptureLaunch.carries("TallyOwnerCopyNoticePreview") else { return }
        _ = ask()
    }

    /// The one text of the notice. True for "Keep on".
    private static func ask() -> Bool {
        let alert = NSAlert()
        alert.messageText = L("Copy conversations when Tally moves them?")
        alert.informativeText = L("When Tally moves a conversation to another account, it will press \"Copy to <account> and continue\" in Claude Code's confirmation for you. The conversation's history and the files Claude read are copied to that account; if the two accounts belong to different organizations, that shares them with the other organization. Every move leaves one more full copy of the conversation.")
        alert.alertStyle = .informational
        alert.addButton(withTitle: L("Keep on"))
        alert.addButton(withTitle: L("Turn off"))
        return CentredAlert.run(alert) == .alertFirstButtonReturn
    }
}
