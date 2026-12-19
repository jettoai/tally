import SwiftUI

enum UsageFormat {
    /// "90%" - the displayed value for a meter under the current mode, or "?" when the figure is
    /// a held-over one its window's reset has already overtaken (`AccountUsage.resetPassed`).
    static func percent(_ metric: UsageMetric, mode: DisplayMode, resetPassed: Bool = false) -> String {
        if resetPassed { return "?" }
        let value = mode == .used ? metric.usedPercent : metric.remainingPercent
        return "\(Int(value.rounded()))%"
    }

    /// The trailing mode word, e.g. "used" / "left".
    static func modeWord(_ mode: DisplayMode) -> String {
        mode == .used ? L("used") : L("left")
    }

    /// Bar fill fraction - matches the displayed number (used or remaining) so the bar and the value
    /// always agree. Colour still keys off used-severity, so it never flips with the toggle.
    static func fillFraction(_ metric: UsageMetric, mode: DisplayMode) -> Double {
        let value = mode == .used ? metric.usedPercent : metric.remainingPercent
        return min(1, max(0, value / 100))
    }

    /// Compact token count, e.g. "842" / "12.3K" / "87.7M" / "29.4B". Three significant digits, so
    /// every column stays the same width whatever the magnitude - token counts span six orders of
    /// magnitude between a single turn and a month of agents, and the exact digits carry no
    /// meaning at the top of that range. Digit-only and locale-independent, matching the app's
    /// other figures.
    static func compactCount(_ value: Int64) -> String {
        let units: [(threshold: Int64, suffix: String)] =
            [(1_000_000_000_000, "T"), (1_000_000_000, "B"), (1_000_000, "M"), (1_000, "K")]
        guard let unit = units.first(where: { abs(value) >= $0.threshold }) else { return "\(value)" }
        let scaled = Double(value) / Double(unit.threshold)
        let decimals = abs(scaled) < 10 ? 2 : (abs(scaled) < 100 ? 1 : 0)
        return String(format: "%.\(decimals)f%@", scaled, unit.suffix)
    }

    /// A 0...1 share as a whole percentage. Anything that would round to zero reads "<1%" instead:
    /// a row is only on the table because it produced something, and "0%" next to a real token
    /// count looks like the two disagree.
    static func sharePercent(_ share: Double) -> String {
        let percent = (share * 100).rounded()
        return percent < 1 && share > 0 ? "<1%" : "\(Int(percent))%"
    }

    /// Compact duration, e.g. "4d 17h" / "42m" - the body shared by the reset countdown and the
    /// fleet forecast.
    static func durationBody(_ seconds: TimeInterval) -> String {
        let days = Int(seconds) / 86_400
        let hours = (Int(seconds) % 86_400) / 3_600
        let minutes = (Int(seconds) % 3_600) / 60
        if days > 0 {
            return hours > 0
                ? String(localized: "\(days)d \(hours)h", bundle: AppLocale.bundle)
                : String(localized: "\(days)d", bundle: AppLocale.bundle)
        }
        if hours > 0 {
            return minutes > 0
                ? String(localized: "\(hours)h \(minutes)m", bundle: AppLocale.bundle)
                : String(localized: "\(hours)h", bundle: AppLocale.bundle)
        }
        return String(localized: "\(max(1, minutes))m", bundle: AppLocale.bundle)
    }

    /// Compact countdown to a reset instant, e.g. "resets in 4d 17h" / "resets in 42m".
    static func resetCountdown(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return L("resetting…") }
        return String(localized: "resets in \(durationBody(seconds))", bundle: AppLocale.bundle)
    }

    // Fixed MM/dd HH:mm in the local timezone (POSIX locale keeps it 24-hour and digit-only regardless
    // of the UI language). Reset instants land on a minute boundary, so seconds carry no information.
    private static let resetFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()

    // Keep the existing compact date for other languages, but avoid the ambiguous
    // month/day order in Turkish. Selected at read time so live language changes work.
    private static let turkishResetFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "tr_TR")
        f.dateFormat = "dd.MM HH:mm"
        return f
    }()

    /// Exact reset instant, e.g. "resets at 07/18 21:36" (local time, fixed MM/dd HH:mm).
    static func resetAbsolute(_ date: Date?) -> String? {
        guard let date else { return nil }
        return String(localized: "resets at \(absoluteBody(date))", bundle: AppLocale.bundle)
    }

    /// Bare "07/18 21:36" (local time) - for labels that carry their own verb (the fleet refill).
    static func absoluteBody(_ date: Date) -> String {
        let formatter = AppLocale.current.language.languageCode?.identifier == "tr"
            ? turkishResetFormatter : resetFormatter
        return formatter.string(from: date)
    }

    /// The hover form of a reset: how long, then when. "resets in 1d 4h · 10/03 17:59". The
    /// countdown is what every reset label shows; the hover adds the clock beside it.
    static func resetHover(_ date: Date?, now: Date = Date()) -> String? {
        guard let date, let countdown = resetCountdown(date, now: now) else { return nil }
        return countdown + " · " + absoluteBody(date)
    }

    /// Bare "2h 13m" until an instant, floored at a minute, so a passed or imminent one reads "1m".
    static func countdownBody(_ date: Date, now: Date = Date()) -> String {
        durationBody(max(60, date.timeIntervalSince(now)))
    }

    /// "2h 13m (8:00 AM)": the countdown a notification or dialog leads with, then its clock in the
    /// app's language: time alone when the instant is today, date and time otherwise. A banner is
    /// read hours later, so the countdown ages while the clock stays true.
    static func noticeCountdown(_ date: Date, now: Date = Date()) -> (countdown: String, clock: String) {
        let clock = Calendar.current.isDate(date, inSameDayAs: now)
            ? AppLocale.shortTime(date) : AppLocale.shortDateTime(date)
        return (countdownBody(date, now: now), clock)
    }

    /// What a window's reset slot says. Decided once, here, so the card's line, the list row's
    /// caption, its hover and its spoken label can never disagree about the state; the renderers
    /// below only choose the words. A new window kind or provider needs no reset code of its own:
    /// it has a `resetsAt` or it does not.
    enum ResetState: Equatable {
        /// A reset is coming at this instant.
        case countdown(Date)
        /// The reset already happened but the figure is held over from before it (`AccountUsage.resetPassed`).
        case passed(Date?)
        /// A session window nobody has used: the provider starts the 5h clock on the first message,
        /// so there is no instant yet. The slot states the fact rather than sitting empty (the
        /// product's promise is "% + time"; a blank reads as a bug).
        case notStarted
        /// Nothing to say, and the slot stays reserved so the columns still line up.
        case absent
    }

    /// The glyph for a slot with no clock to show (the one allowed no-data glyph, escaped so the
    /// source holds no literal dash).
    static let noResetGlyph = "\u{2014}"

    static func resetState(_ metric: UsageMetric, resetPassed: Bool) -> ResetState {
        if resetPassed { return .passed(metric.resetsAt) }
        if let date = metric.resetsAt { return .countdown(date) }
        if metric.kind == .session && metric.usedPercent == 0 { return .notStarted }
        return .absent
    }

    /// A tight cell can pack days and hours with no space ("1d8h", "4d17h") from 24h up to ten days.
    static func packsHours(_ state: ResetState, now: Date = Date()) -> Bool {
        guard case .countdown(let date) = state else { return false }
        let seconds = Int(max(60, date.timeIntervalSince(now)))
        return seconds >= 86_400 && seconds < 10 * 86_400
    }

    /// The list row's caption, floored to the hour from a day up ("4d 17h", "2d" on a whole day) and
    /// to one unit below it ("17h", "42m", never under "1m"). The exact clock stays in the hover.
    /// `hours: false` is the 3 and 4 window cells, too tight for two units: one unit, hours under 72h
    /// ("47h"), days from there ("3d"); with `packed: true` 24h to ten days read "1d8h" or "4d17h" ("2d" on a whole day) instead.
    /// The units reuse the keys `durationBody` already localizes.
    static func resetCompact(_ state: ResetState, now: Date = Date(), hours: Bool = true, packed: Bool = false) -> String {
        switch state {
        case .countdown(let date):
            let seconds = Int(max(60, date.timeIntervalSince(now)))
            if !hours, packed, packsHours(state, now: now) {
                let h = seconds % 86_400 / 3_600
                if h > 0 { return String(localized: "\(seconds / 86_400)d\(h)h", bundle: AppLocale.bundle) }
                return durationBody(TimeInterval(seconds / 86_400 * 86_400))
            }
            if hours, seconds >= 86_400 { return durationBody(TimeInterval(seconds / 3_600 * 3_600)) }
            // A tight cell: hours alone up to 71h ("47h"), days alone from 72h ("3d").
            if !hours, seconds >= 72 * 3_600 { return durationBody(TimeInterval(seconds / 86_400 * 86_400)) }
            if !hours, seconds >= 86_400 { return String(localized: "\(seconds / 3_600)h", bundle: AppLocale.bundle) }
            if seconds >= 3_600 { return durationBody(TimeInterval(seconds / 3_600 * 3_600)) }
            return durationBody(TimeInterval(seconds))
        case .passed, .notStarted: return noResetGlyph
        case .absent: return ""
        }
    }

    /// The full sentence (the card's reset line and the row's spoken label): "resets in 4d 17h".
    static func resetSentence(_ state: ResetState, now: Date = Date()) -> String? {
        switch state {
        case .countdown(let date): resetCountdown(date, now: now)
        case .passed: L("Reset passed, awaiting refresh")
        case .notStarted: L("5h starts on first use")
        case .absent: nil
        }
    }

    /// The row's hover: the sentence, plus the exact clock while a reset is still ahead.
    static func resetHelp(_ state: ResetState, now: Date = Date()) -> String? {
        if case .countdown(let date) = state { return resetHover(date, now: now) }
        return resetSentence(state, now: now)
    }

    /// The widest captions `resetCompact` can produce, which a test measures against the reserved
    /// column (`AccountListRowView.resetWidth`).
    static var resetCompactTemplates: [String] {
        [durationBody(29 * 86_400), durationBody(23 * 3_600), durationBody(59 * 60),
         String(localized: "\(71)h", bundle: AppLocale.bundle)]
    }

    /// The widest packed caption ("9d23h"), against `AccountListRowView.resetWidthPacked`.
    static var resetCompactPackedTemplates: [String] { [String(localized: "\(9)d\(23)h", bundle: AppLocale.bundle)] }

    /// The widest caption with hours (`resetCompact` default), against `AccountListRowView.resetWidthWide`.
    static var resetCompactWideTemplates: [String] { [durationBody(29 * 86_400 + 23 * 3_600)] }

    /// Per row, the columns whose countdown is its column's soonest (within a minute: ties all light).
    /// Only `.countdown` competes; a column lights nothing unless one of its countdowns is later.
    static func soonestResets<Column: Hashable>(_ rows: [[Column: ResetState]]) -> [Set<Column>] {
        var span: [Column: (soonest: Date, latest: Date)] = [:]
        for row in rows {
            for (column, state) in row {
                guard case .countdown(let date) = state else { continue }
                let known = span[column] ?? (date, date)
                span[column] = (min(known.soonest, date), max(known.latest, date))
            }
        }
        // The cut is the soonest plus a minute, and exists only where the latest falls at or past it.
        let cut = span.compactMapValues { range -> Date? in
            let limit = range.soonest.addingTimeInterval(60)
            return range.latest >= limit ? limit : nil
        }
        return rows.map { row in
            Set(row.compactMap { column, state -> Column? in
                if case .countdown(let date) = state, let limit = cut[column], date < limit { return column }
                return nil
            })
        }
    }

    /// The widest strings the countdown can realistically show, for reserving layout width
    /// (hidden templates) so the per-second string changes never push neighboring views around.
    /// Localized, so the reservation is right in every UI language.
    static var updatesInTemplates: [String] {
        [String(localized: "refreshes in \(durationBody(59 * 60))", bundle: AppLocale.bundle),
         L("refreshing…")]
    }

    /// Reserve both compact units, not a hardcoded English minute abbreviation.
    static var updatesInFigureTemplates: [String] { [figure(59), figure(59 * 60)] }

    /// Fractional hours in the advisor's weekly summary, with the app's decimal separator.
    static func hoursBody(_ hours: Double) -> String {
        let number = hours.formatted(.number.precision(.fractionLength(1)).locale(AppLocale.current))
        return String(localized: "\(number)h", bundle: AppLocale.bundle)
    }

    static func percentPerHour(_ rate: Double) -> String {
        String(localized: "\(Int(rate.rounded()))%/h", bundle: AppLocale.bundle)
    }

    /// Countdown to the next scheduled poll, e.g. "refreshes in 42s". Once the deadline passes the
    /// poll is running (the CLIs take a dozen seconds), so it reads "refreshing…" - a countdown
    /// that sat at zero looked broken. Deliberately NOT "updates in": the moment the app grew
    /// real Sparkle updates, "updates in 3m" read as "the app updates itself in 3 minutes".
    static func updatesIn(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = Int(date.timeIntervalSince(now).rounded())
        guard seconds > 0 else { return L("refreshing…") }
        return String(localized: "refreshes in \(figure(seconds))", bundle: AppLocale.bundle)
    }

    /// The bare figure of that countdown ("42s", "3m"), for a header too narrow for the sentence
    /// (B-1253). The same token every language's sentence already embeds, so it needs no strings of
    /// its own. Nil once due, where the sentence would say "refreshing…".
    static func updatesInFigure(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = Int(date.timeIntervalSince(now).rounded())
        return seconds > 0 ? figure(seconds) : nil
    }

    private static func figure(_ seconds: Int) -> String {
        seconds < 60
            ? String(localized: "\(seconds)s", bundle: AppLocale.bundle)
            : String(localized: "\(seconds / 60)m", bundle: AppLocale.bundle)
    }
}
