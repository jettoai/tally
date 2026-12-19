import SwiftUI

/// What to paste when Tally found a provider's CLI but the user's own Terminal cannot (B-3745,
/// B-4829): one line that puts its folder on the shell's PATH, or the full path to type instead.
/// A quiet block, not a warning: it sits on the "all set" pages (the welcome window's success page
/// and Settings' "Account added"), where a yellow card would contradict the green tick above it.
/// `copy` writes the pasteboard unless the caller replaces it (a held welcome preview copies nothing).
struct PathFixBlock: View {
    let advice: PathAdvice
    var copy: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    var font: Font = .system(size: 13)

    var body: some View {
        let line = advice.fixCommand ?? advice.fullPath
        VStack(alignment: .leading, spacing: 8) {
            Text(String(format: advice.fixCommand == nil ? L("To run %@ yourself, type its full path:")
                                                         : L("To run %@ yourself, add that folder once:"),
                        advice.cliName))
                .font(font).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Text(verbatim: line).font(.system(size: 12.5, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                Spacer(minLength: 0)
                Button(L("Copy")) { copy(line) }.controlSize(.small).fixedSize().layoutPriority(2)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            if advice.fixCommand != nil {
                Text(L("Then open a new Terminal window. Tally never edits your shell files."))
                    .font(font).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
