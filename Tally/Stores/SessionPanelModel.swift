import Foundation
import Observation

// THE MERGED SESSIONS PAGE'S SNAPSHOT, as the app holds it. Rust decides everything on it (groups,
// order, what is unseen, search, tones: `session_panel_build`); this file only carries the scan's
// facts across, keeps the last seats, and says whose answer is still current.

/// What a scan was asked for, read on the main actor at the moment it started.
struct SessionPanelRequest: Sendable {
    var epoch: Int
    var seats: [FfiPanelRow]
    var query: String
    var savedOrder: [String]
}

/// One scan's panel, with the supervisors the outside-window census compares against.
struct SessionPanelResult: @unchecked Sendable {
    var epoch: Int
    var panel: FfiPanel
    var supervisors: [FfiCensusSupervisor]
    /// The roster rows this very scan read, by the window key Rust gave them (`<pid>:<start>`): what a
    /// cell's click and hover are answered from, so a cell never meets a row of another scan.
    var sources: [String: SessionRosterStore.SessionRow] = [:]
}

@MainActor
@Observable
final class SessionPanelModel {
    private(set) var panel: FfiPanel?
    /// The rows of the scan `panel` came from, set and cleared with it, never on their own.
    private(set) var sources: [String: SessionRosterStore.SessionRow] = [:]
    /// How many rows the last table had, for a skeleton of the same height (3 at least).
    @ObservationIgnored private var lastRowCount = 0
    var skeletonRows: Int { max(3, lastRowCount) }
    /// Windows the scan saw whose tool Rust could not place in either column (no account on any of the
    /// three sources yet, or neither Claude nor Codex).
    var unplaced: Int { Int(panel?.unconfirmed ?? 0) }
    /// "Nothing is running" only when a scan landed and found neither a row nor a window it could not place.
    var nothingRunning: Bool { panel.map { $0.rows.isEmpty && $0.unconfirmed == 0 } ?? false }
    private(set) var externals: FfiPanelExternals = .notScanned
    /// The search box. A change takes effect with the next scan (`SessionRosterStore.refresh`).
    var query = ""

    /// Installed where the settings are, like `SessionRosterStore.sortsByState`: this file is compiled
    /// into a harness that has none.
    @ObservationIgnored var savedOrder: () -> [String] = { [] }
    @ObservationIgnored var accountIDs: () -> [String] = { [] }

    /// THE SEATS ARE TAKEN WHEN THE FIRST HOST OPENS THE PAGE and dropped when the last one closes. A
    /// second host opening while one is up changes nothing; `epoch` is what lets a scan that began
    /// before the page was (re)opened, or before a drag moved the rows, be told apart from the first
    /// one after it, whose seats it would otherwise hand back.
    @ObservationIgnored private(set) var seats: [FfiPanelRow] = []
    @ObservationIgnored private(set) var epoch = 0
    @ObservationIgnored private var viewers = 0

    @ObservationIgnored private var externalsAt: Date?
    @ObservationIgnored private var externalsRunning = false
    @ObservationIgnored private var externalsForced = false
    /// The census walks the whole process table, so it runs far less often than the roster scan.
    static let externalsInterval: TimeInterval = 30

    var isOpen: Bool { viewers > 0 }

    func open() {
        viewers += 1
        if viewers == 1 { retake() }
    }

    func close() {
        viewers = max(0, viewers - 1)
        if viewers == 0 { retake() }
    }

    /// The table goes with the seats: a page reopened draws its skeleton until a scan of its own lands,
    /// never the table it was left with (its rows would move under the hand when the first scan arrives).
    private func retake() {
        seats = []
        panel = nil
        sources = [:]
        epoch += 1
    }

    /// The reload button's ask: the next scan also takes a new census.
    func requestFresh() { externalsForced = true }

    /// What the scan about to start needs, or nil while no page is open (nothing is built for nobody).
    func request() -> SessionPanelRequest? {
        guard isOpen else { return nil }
        return SessionPanelRequest(epoch: epoch, seats: seats, query: query, savedOrder: savedOrder())
    }

    /// Keep a scan's panel unless the page was reopened or closed since it began.
    @discardableResult
    func accept(_ result: SessionPanelResult) -> Bool {
        guard isOpen, result.epoch == epoch else { return false }
        seats = result.panel.seats
        panel = result.panel
        sources = result.sources
        lastRowCount = result.panel.rows.count
        return true
    }

    /// The table the page draws, decided in Rust from the last snapshot; nil until the first scan lands.
    func table(quotas: [FfiAccountQuota], sortByState: Bool) -> FfiPanelTable? {
        panel.map { sessionPanelTable(rows: $0.rows, quotas: quotas, sortByState: sortByState) }
    }

    /// A drag's new project order, taken now rather than at the next scan: the seats are what the next
    /// scan keeps, and the rows are what the page is drawing. A scan already running began with the old
    /// seats, so its answer is dropped (the epoch) instead of putting them back.
    func reorder(_ order: [String]) {
        epoch += 1
        seats = sessionPanelReorder(seats: seats, order: order)
        guard var current = panel else { return }
        current.rows = sessionPanelReorder(seats: current.rows, order: order)
        current.seats = seats
        panel = current
    }

    /// Whether a census should start now: none in flight, and the last one old, absent or asked for.
    func beginExternals(now: Date = Date()) -> Bool {
        let stale = externalsAt.map { now.timeIntervalSince($0) >= Self.externalsInterval } ?? true
        guard isOpen, !externalsRunning, stale || externalsForced else { return false }
        externalsRunning = true
        externalsForced = false
        return true
    }

    func finishExternals(_ found: FfiPanelExternals, now: Date = Date()) {
        externals = found
        externalsAt = now
        externalsRunning = false
    }
}

extension SessionPanelResult {
    /// The scan's own work, off the main thread: each row's supervisor generation is read once and
    /// used for the roster candidate and for the census. The demo page is Rust's fixture and reads
    /// nothing of this machine.
    nonisolated static func build(_ rows: [SessionRosterStore.SessionRow], _ request: SessionPanelRequest,
                                  stateDir: URL = supervisorStateDir,
                                  demo: Bool = DemoUsage.isActive) -> SessionPanelResult {
        let entries = rows.map { entry($0) }
        let supervisors = entries.compactMap(\.supervisor)
        let sources = demo ? [:] : Dictionary(
            zip(entries.indices.map { key(entries[$0].scan.candidate, $0) }, rows), uniquingKeysWith: { first, _ in first })
        let panel = demo
            ? sessionPanelDemo(seats: request.seats, query: request.query)
            : sessionPanelBuild(scan: entries.map(\.scan), stateDir: stateDir.path, savedOrder: request.savedOrder,
                                seats: request.seats, query: request.query)
        return SessionPanelResult(epoch: request.epoch, panel: panel, supervisors: supervisors, sources: sources)
    }

    /// The window key Rust gives a scan row (`panel.rs key_of`), read off the same candidate it is handed;
    /// a test builds a real panel and finds every window's key here.
    nonisolated private static func key(_ c: FfiSendCandidate, _ index: Int) -> String {
        if let pid = c.supervisorPid { return "\(pid):\(c.supervisorStart ?? "")" }
        if let pid = c.pid { return "p\(pid):" }
        return "row\(index):"
    }

    nonisolated private static func entry(_ row: SessionRosterStore.SessionRow,
                                          generation: (Int32) -> Int64? = SessionMonitoring.generation)
        -> (scan: FfiPanelScanRow, supervisor: FfiCensusSupervisor?) {
        let pid = Int32(row.id)
        let start = pid.flatMap(generation)
        let child = row.childPid.flatMap { childPid in
            Int32(exactly: childPid).flatMap(generation).map { (UInt32(childPid), $0) }
        }
        let candidate = FfiSendCandidate(
            address: nil, pid: row.childPid.flatMap { UInt32(exactly: $0) },
            supervisorPid: pid.flatMap { UInt32(exactly: $0) }, directory: row.directory,
            provider: row.providerID, state: row.record?.state,
            supervisorStart: start.map(String.init), bindingId: nil)
        let scan = FfiPanelScanRow(candidate: candidate, account: row.accountID,
                                   since: row.since?.formatted(.iso8601), reason: row.reason)
        guard let pid, let start else { return (scan, nil) }
        return (scan, FfiCensusSupervisor(pid: UInt32(pid), startUs: start, address: nil, childPid: child?.0,
                                          childStartUs: child?.1, sendCapabilities: []))
    }
}
