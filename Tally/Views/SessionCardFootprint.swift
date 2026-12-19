import SwiftUI

// WHAT THE SESSION IS DOING TO THE MACHINE, as the card draws it. Split from SessionCardView.swift
// on file size, along the seam the card itself already reads: everything above this line is what a
// session IS (its name, its account, what it has spent), and this is the one MEASUREMENT on it -
// taken by a store that samples whether or not the page is on screen (`ProcessFootprintStore`),
// decided in pure functions next door (`ProcessTree.segments`, `FootprintTrend.swift`), and drawn
// here because only a view has the bundle the plurals come out of and the colour a warning is
// marked in.
//
// TWO ROWS, AND THE READINGS ARE ON THE SECOND ONE - which is now a file of its own for size
// (SessionCardTrendRow.swift), along this very seam. Each trended metric is drawn as one group -
// its shape, its current figure, and the ceiling it came off - because those three are about the
// same number and had been laid out as two separate rows of three, where nothing said which figure
// belonged to which line (Albert, 2026-08-15: "is the current value even in there? it looks like
// only peaks"). What is left on the first row is what has no shape: the fan-out and the writing.
// The ports left this pair of rows altogether and are a column of the load line, being the one
// reading here that is a fact about the machine rather than about the session
// (`SessionMachineRow`).
extension SessionCardView {

    /// What this session's process tree is doing, or nothing for a sleeping window: it has no
    /// Claude Code under it, so a reading still in the store from before it slept (processes,
    /// ports, background jobs) would describe a tree that is gone. Every card line that reads the
    /// footprint goes through here.
    var sessionCardFootprint: ProcessFootprint? {
        row.state == .sleeping ? nil : ProcessFootprintStore.shared.footprints[row.id]
    }

    /// Every field of the footprint, or nothing at all when this session's tree cannot be read: the
    /// numbers come from a store that samples whether or not this page is on screen, so "no entry"
    /// covers both the tick that has not happened yet and the supervisor that has ended, and
    /// neither of those is a card's business to explain.
    ///
    /// THE PLURALS ARE DECIDED HERE, where the bundle is, and the shape of the line is decided in a
    /// pure function the assertion harness can state without one (`ProcessTree.segments`).
    var sessionFootprintSegments: [ProcessFootprintSegment] {
        guard let footprint = sessionCardFootprint else { return [] }
        return ProcessTree.segments(footprint,
                                    unit: L(footprint.processes == 1 ? "proc" : "procs"),
                                    agentUnit: L(footprint.agents == 1 ? "agent" : "agents"),
                                    // ONE WORD FOR ONE AND FOR MANY, unlike the two above: this
                                    // field says WHERE those processes came from rather than what
                                    // they are, so English has no plural to make of it and a
                                    // translator is not handed two keys that would take one phrase.
                                    //
                                    // AND IT SAYS `background jobs` RATHER THAN `background`,
                                    // because the bare word meant two different things on one page:
                                    // here it is what THIS session left running (a job whose own
                                    // shell exited, matched back by the group it carries), and in
                                    // the rollup above the board it was work no session accounts
                                    // for at all. That rollup is now a card of its own and says
                                    // `unclaimed` (`SessionGhostCardView`); this one names the
                                    // things it is counting, and the two can no longer be read as
                                    // one reading (Albert, 2026-09-03).
                                    backgroundUnit: L("background jobs"))
    }

    /// What this session is holding open, in every spelling the identity row may choose from, widest
    /// and most informative first (`ProcessTree.portsSpellings`). Empty when it holds nothing.
    var sessionPortsSpellings: [String] {
        guard let footprint = sessionCardFootprint else { return [] }
        return ProcessTree.portsSpellings(footprint)
    }

    /// The same ports with every name said and every port listed, whatever the row had room to
    /// print (`SessionMachineRow` hands this to VoiceOver).
    var sessionPortsSpoken: String? {
        guard let footprint = sessionCardFootprint else { return nil }
        return ProcessTree.portsSpoken(footprint)
    }

    /// The fields no shape is kept for, in the order the whole line is written in: how many agents
    /// are working and what is being written (`FootprintTrendMetric`). The three that DO have a
    /// shape are drawn with it, in the trend row below, and the ports are a column of the load line.
    var sessionFootprintRest: [ProcessFootprintSegment] {
        sessionFootprintSegments.filter { FootprintTrendMetric($0.kind) == nil }
    }

    /// The first row, drawn from the pieces rather than from one string, because one field of it
    /// can be a warning and the rest of the line must not become one with it.
    ///
    /// QUIETER THAN THE ROW BELOW IT, which is new: these are the fields a card carries only when
    /// there is something to say (a fan-out, heavy writing), and the figures somebody opened this
    /// board to read are the ones under them.
    ///
    /// A WARNING IS NOT A COLOUR, WHEREVER THERE IS ROOM TO SAY SO IN SOMETHING ELSE. The amber says
    /// "look here" to most people and nothing at all to somebody who cannot separate it from the
    /// tertiary grey beside it, so on a row of WORDS - this one, an account card
    /// (`AccountCardView`) - the mark carries the meaning and the colour only makes it faster to
    /// find. The room is what the rule is contingent on: nine points of triangle beside a sentence
    /// is a sentence with a triangle in it, and the same nine points on the eleven-point shape one
    /// row down is a figure with its readings covered. So the trend row states the second channel
    /// differently rather than dropping it (`FootprintSparklineView.alert`, `figure`). VoiceOver
    /// gets neither channel anywhere, and is handed the condition in words on both rows.
    ///
    /// NO HOVER AND NO BADGE. The explanation lives in the line itself, where the number it is
    /// about already is; a callout would be a second surface to open for a sentence that fits
    /// beside the number, and this card just had one taken off it.
    @ViewBuilder
    var sessionFootprint: some View {
        let rest = sessionFootprintRest
        if !rest.isEmpty {
            rest.enumerated()
                .reduce(Text(verbatim: "")) { line, part in
                    let lead = part.offset == 0 ? Text(verbatim: "")
                                                : Text(verbatim: pickEffortSeparator)
                    return line + lead + Self.drawn(part.element.text, level: part.element.level)
                }
                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.tail)
                // A style a run sets for itself wins over the one the view sets around it, which is
                // what lets the warned field carry the amber while the rest of the line does not.
                .accessibilityLabel(Self.spoken(rest))
        }
    }

    /// One field as it is drawn, with a warning marked as well as coloured.
    static func drawn(_ text: String, level: FootprintAlertLevel) -> Text {
        guard let tint = level.tint else { return Text(verbatim: text) }
        return (Text(Image(systemName: "exclamationmark.triangle.fill")) + Text(verbatim: " ")
                    + Text(verbatim: text))
            .foregroundStyle(tint)
    }

    /// The same fields for a reader who cannot see them, with every warning said rather than drawn.
    /// Read as a list, because it is one: the separator between fields is a dot on screen and a
    /// pause in speech.
    static func spoken(_ segments: [ProcessFootprintSegment]) -> String {
        segments.map { segment in
            guard let warning = warning(about: segment.kind, level: segment.level) else {
                return segment.text
            }
            return "\(segment.text), \(warning)"
        }.joined(separator: ", ")
    }

    /// What a warning is about, in the words a person would use for it.
    ///
    /// THE TWO TIERS ARE TWO DIFFERENT SENTENCES, which is the whole of what the colour says to
    /// everybody else: the residue ones all name the IDLENESS, because that is why they are
    /// warnings at all (the same numbers on a working session are just work), and the
    /// machine-level ones name the MACHINE, because that is why they are said whether or not a turn
    /// is running (`FootprintAlarm`). A listener who was given one sentence for both would be told
    /// a working session is idle.
    ///
    /// The disk has no machine-level tier to name, because a write rate has no ceiling to be a
    /// share of and so no track that could light one (`FootprintAlertState`). That pair falls
    /// through to nothing rather than borrowing the idle sentence for a state it cannot be in.
    static func warning(about kind: ProcessFootprintSegment.Kind,
                        level: FootprintAlertLevel) -> String? {
        switch level {
        case .calm: nil
        case .saturation:
            switch kind {
            case .cpu: L("using most of this machine's CPU")
            case .memory: L("holding most of this machine's memory")
            default: nil
            }
        case .residue:
            switch kind {
            case .cpu: L("high CPU while nothing is running")
            case .disk: L("writing to disk while nothing is running")
            case .memory: L("holding a lot of memory while nothing is running")
            default: nil
            }
        }
    }
}

/// The load line's ports, as the widest spelling that fits whole in the room its column has
/// (`SessionMachineRow`), or nothing when none does.
///
/// NOT A `ViewThatFits` (TALLY-8Z): the card is laid out again on every reading, and a
/// `ViewThatFits` measures every candidate on every pass, on every card holding a port. The
/// candidates' widths only change with the spellings, so they are measured here as hidden texts,
/// the room as this view's own width, and one spelling is drawn: the first that fits, as before.
struct SessionCardPorts: View {
    let spellings: [String]
    @State private var widths: [String: CGFloat] = [:]
    @State private var room: CGFloat = 0

    private var chosen: String? { spellings.first { (widths[$0] ?? .infinity) <= room } }

    var body: some View {
        ZStack(alignment: .trailing) {
            // Unique by construction (`ProcessTree.portsSpellings`).
            ForEach(spellings, id: \.self) { spelling in
                Self.label(spelling).hidden()
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { widths[spelling] = $0 }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { room = $0 }
        .overlay(alignment: .trailing) {
            if let chosen { Self.label(chosen) }
        }
    }

    private static func label(_ spelling: String) -> some View {
        Text(verbatim: spelling)
            .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
            .lineLimit(1).fixedSize()
            .padding(.leading, 2)
    }
}
