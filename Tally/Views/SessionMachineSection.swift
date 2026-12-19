import SwiftUI

/// "THIS MAC": what the supervised windows and the work no window accounts for are doing to the
/// machine, under the table and folded away until asked for. The one line it shows folded is the sum;
/// unfolded it is each window's own load line (`SessionMachineRow`, which opens its trend lines) and the leftover checkouts
/// (`SessionGhostCardView`). The numbers come from the sampler, which runs only while the Sessions
/// page is on screen (`ProcessFootprintStore.beginViewing`).
struct SessionMachineSection: View {
    let rows: [SessionRosterStore.SessionRow]
    let unclaimed: [ProjectLoad]
    let mark: SessionBoardGhosts.Mark?
    let store: UsageStore
    let settings: SettingsStore
    /// Windows and leftovers together, each process once (Rust's `session_machine_total`).
    let total: FfiMachineTotal?
    /// Folded until asked for, and it stays as it was left (`-sessionMachineOpen YES` opens it for a capture).
    @AppStorage("sessionMachineOpen") private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy(duration: 0.2)) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 9)
                    Text(L("This Mac")).font(.caption.weight(.medium))
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(expanded ? L("expanded") : L("collapsed")))
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(rows) { row in
                        SessionMachineRow(row: row, store: store, settings: settings,
                                          marked: mark == .session(row.id))
                    }
                    ForEach(unclaimed, id: \.root) { project in
                        SessionGhostCardView(project: project, marked: mark == .unclaimed(project.root))
                    }
                }
            }
        }
        .padding(.horizontal, TallyMetrics.cardPaddingH)
        .padding(.vertical, TallyMetrics.cardPaddingV - 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tallyCard()
    }

    /// Processes, the cores they spend, their memory and how many checkouts have something left running.
    /// The CPU is left out until something has been read twice: a 0% there would be a reading nobody took.
    private var summary: String {
        let processes = Int(total?.processes ?? 0)
        var parts = ["\(processes) \(L(processes == 1 ? "proc" : "procs"))"]
        if let cpu = total?.cpu { parts.append("CPU \(Int(cpu.rounded()))%") }
        if let text = ProcessTree.memoryText(total?.memory ?? 0) { parts.append(text) }
        let leftovers = SessionBoardGhosts.running(unclaimed)
        if leftovers > 0 { parts.append("\(leftovers) \(L(leftovers == 1 ? "leftover project" : "leftover projects"))") }
        return parts.joined(separator: " \u{00B7} ")
    }
}

/// ONE WINDOW'S LOAD, ON ONE LINE: its name (branch included), how many processes, the CPU it spends,
/// its memory and the ports it holds open, in columns that line up down the list. The figures, the
/// warning tints and the port spellings are the sampler's own, drawn exactly as the old card drew
/// them (`SessionCardView.drawn`, `ProcessTree.portsSpellings`); the rest (background jobs, the
/// busiest process names, the fan-out) is one hover away.
struct SessionMachineRow: View {
    let row: SessionRosterStore.SessionRow
    let store: UsageStore
    let settings: SettingsStore
    var marked: Bool = false
    /// Whether its trend lines are open under it; not saved, and any number of rows can be open at once.
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let card = SessionCardView(row: row, store: store, settings: settings, marked: marked)
        // A row with no load reading has nothing to open: neither the fan-out and the writing nor a trend.
        let canOpen = card.hasDetail
        VStack(alignment: .leading, spacing: 0) {
            if canOpen {
                Button { withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { open.toggle() } } label: { line(card) }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(open ? L("expanded") : L("collapsed")))
            } else {
                line(card)
            }
            if open && canOpen {
                // Indented under the name, past the chevron and the icon.
                card.padding(.leading, 32)
            }
        }
    }

    private func line(_ card: SessionCardView) -> some View {
        let segments = card.sessionFootprintSegments
        let ports = card.sessionPortsSpellings
        return HStack(spacing: 6) {
            // The same chevron as the section's own title; a row with nothing to open keeps its place.
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 9)
                .opacity(card.hasDetail ? 1 : 0)
            ProviderIconView(providerID: row.providerID ?? "", size: 11, usesProviderColor: true)
            Text(row.title).font(.caption).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            diskWarning(segments)
            card.overlaySessionBadge
            if marked { SessionCardView.flameMark }
            figure(segments, .processes, width: 48)
            figure(segments, .cpu, width: 70)
            figure(segments, .memory, width: 58)
            Group {
                if ports.isEmpty { Color.clear } else {
                    SessionCardPorts(spellings: ports)
                        .accessibilityLabel(card.sessionPortsSpoken ?? ports[0])
                }
            }
            .frame(width: 104, height: 14)
        }
        .frame(height: 22)
        .contentShape(Rectangle())
        .opacity(row.isReporting ? 1 : SessionCardView.quietCardOpacity)
        .tallyTooltip(hover(segments))
    }

    /// A figure in its own right-aligned column; an empty one keeps its place so the others stay put.
    private func figure(_ segments: [ProcessFootprintSegment], _ kind: ProcessFootprintSegment.Kind, width: CGFloat) -> some View {
        Group {
            if let segment = segments.first(where: { $0.kind == kind }) {
                SessionCardView.drawn(Self.bare(segment), level: segment.level)
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    .accessibilityLabel(Text(SessionCardView.spoken([segment])))
            } else {
                Color.clear
            }
        }
        .frame(width: width, alignment: .trailing)
    }

    /// The disk is the one field with no column, so a warning on it is marked beside the name, folded or not:
    /// the same triangle and tint a figure wears, and the same sentence for the hover and for VoiceOver.
    @ViewBuilder
    private func diskWarning(_ segments: [ProcessFootprintSegment]) -> some View {
        if let disk = segments.first(where: { $0.kind == .disk && $0.level != .calm }) {
            SessionCardView.drawn("", level: disk.level).font(.caption2)
                .tallyTooltip(SessionCardView.spoken([disk]))
                .accessibilityLabel(Text(SessionCardView.spoken([disk])))
        }
    }

    /// What the columns leave out, said once: the fan-out and background jobs, and the process that
    /// carries the CPU and the memory. A warned field is said the way VoiceOver says it.
    private func hover(_ segments: [ProcessFootprintSegment]) -> String {
        segments.filter { [.agents, .background, .disk].contains($0.kind) || $0.aside != nil }
            .map { segment in
                let said = segment.level == .calm ? segment.text : SessionCardView.spoken([segment])
                return [said, segment.aside].compactMap { $0 }.joined(separator: " ")
            }
            .joined(separator: "\n")
    }
}

extension SessionMachineRow {
    /// The figure without the process it is blamed on, which the hover names: " (node)" is the sampler's
    /// own spelling, taken off the end of the sampler's own text.
    static func bare(_ segment: ProcessFootprintSegment) -> String {
        guard let aside = segment.aside, segment.text.hasSuffix(" (\(aside))") else { return segment.text }
        return String(segment.text.dropLast(aside.count + 3))
    }
}
