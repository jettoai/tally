import AppKit
import SwiftUI

/// The window of the edge strip: a borderless panel that takes keys only on a click, drawn as
/// one outline (`EdgeOutline`). It is the ONLY place that sizes or positions that window: the size
/// follows from how many rings there are and how far the widest card reaches, and is written when
/// those change. SwiftUI inside only draws.
///
/// The window is transparent around the outline, and the window server lets a click through a fully
/// transparent pixel (measured: `NSWindow.windowNumber(at:)` answers the window underneath there and
/// this panel on the outline), so the unused area costs nothing. For the same reason a pointer over
/// that area sends this window nothing; while a card is open the pointer is followed by a global
/// monitor too, so leaving through it still closes the card.
@MainActor
final class EdgeStripController {
    static let shared = EdgeStripController()

    let state = EdgeStripState()
    private(set) var panel: EdgeStripPanel?
    private var hover = FfiEdgeHoverState(shown: nil, pinned: nil, pending: nil)
    private var timer: Timer?
    private var refreshTimer: Timer?
    private var waits = EdgeWaitQueue()
    private var waitTask: Task<Void, Never>?
    private var region: Region = .outside
    private var globalMonitor: Any?
    private var outsidePress: Any?
    private var localPress: Any?
    private var observing = false
    let placement = EdgeStripPlacement()
    private var viewingLoad = false

    /// Whether the strip is asked for. The window itself is up only while there is a ring to draw:
    /// accounts arrive after launch, so an empty first read must not drop the request.
    private(set) var isVisible = false

    private enum Region: Equatable { case ring(Int), card, strip, orb, outside }

    // MARK: Show and hide

    func show() {
        isVisible = true
        let panel = panel ?? makePanel()
        self.panel = panel
        placement.begin(capture: capturing || DemoUsage.isActive) { [weak self] in
            guard let self, self.isVisible, let panel = self.panel else { return }
            self.place(panel)
        }
        PanelPinLevel.apply(to: panel, pinned: true)
        refresh()
        observe()
    }

    func hide() {
        if capturing { return }
        isVisible = false
        waits = EdgeWaitQueue()
        panel?.cancelDrag()
        refreshTimer?.invalidate()
        refreshTimer = nil
        placement.end()
        resetHover()
        panel?.orderOut(nil)
    }

    /// Drops everything the pointer set up: timer, open and pinned card, pending open, the region and
    /// the global monitor. The next pointer move decides the region afresh.
    private func resetHover() {
        dismissWait()
        closeDetails()
        timer?.invalidate()
        timer = nil
        stopFollowing()
        hover = FfiEdgeHoverState(shown: nil, pinned: nil, pending: nil)
        state.shown = nil
        state.pinned = nil
        state.keyboardIndex = nil
        region = .outside
        updateViewing()
    }

    var captureMode: String?
    /// The mode asked for at launch; a change of rings re-arms `captureMode` from it.
    var captureRequest: String?
    /// A capture launch also opens the dashboard window, which unpins; the held strip stays for the picture.
    var capturing = false

    /// Holds the capture's card open once the rings exist (accounts arrive after launch).
    private func applyCapture() {
        guard let mode = captureMode, !state.rings.isEmpty else { return }
        captureMode = nil
        let index: Int? = switch mode.lowercased() {
        case "claude": state.rings.firstIndex { $0.providerID == "claude" }
        case "codex": state.rings.firstIndex { $0.providerID == "codex" }
        case "pool": state.rings.firstIndex { $0.providerID == "pool" }
        case "orb" where !DemoUsage.isActive: state.rings.count
        default: nil
        }
        if let index { hover.shown = UInt8(index); state.shown = index }
        if !DemoUsage.isActive, WindowSnapshot.directory != nil {
            if mode == "picker" {
                if state.total > 0 { expand(state.rings.count) } else { captureMode = mode }
            } else if mode == "machines" || mode == "account" {
                if let i = state.rings.firstIndex(where: { $0.providerID == (mode == "machines" ? "pool" : "claude") }) {
                    expand(i)
                } else { captureMode = mode }
            }
        }
    }

    // MARK: Model and window

    private func refresh() {
        let rings = EdgeStripStore.rings(showUsed: SettingsStore.shared.displayMode == .used)
        // An open or pinned card is an index into the rings: once the list of providers changes it
        // would name another provider (or none), so close it rather than show the wrong one.
        if rings.map(\.providerID) != state.rings.map(\.providerID) {
            resetHover()
            captureMode = captureRequest
        }
        if state.rings != rings { state.rings = rings }
        let deadline = rings.compactMap(\.refreshAt).min()
        if refreshTimer?.fireDate != deadline {
            refreshTimer?.invalidate()
            refreshTimer = deadline.map { date in
                let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
                RunLoop.main.add(timer, forMode: .common)
                return timer
            }
        }
        let rows = SessionRosterStore.shared.rows
        let waiting = EdgeConversations.waitingRows(in: rows)
        if state.waiting != waiting.count { state.waiting = waiting.count }
        if state.total != rows.count { state.total = rows.count }
        let summary = EdgeConversations.summary(waiting: waiting, total: rows.count)
        let detail = DemoUsage.isActive ? "DEMO · " + summary : summary
        if state.orbDetail != detail { state.orbDetail = detail }
        applyCapture()
        updateViewing()
        guard isVisible, let panel else { return }
        if state.rings.isEmpty {
            panel.cancelDrag()
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        place(panel)
        // A reading can arrive during a Space transition. Leave the window ordering alone.
        if !panel.isVisible { panel.orderFrontRegardless() }
        if !capturing { reconcileWaits(waitSeats()) }
    }

    // MARK: Quiet, non-activating wait preview

    func previewForCapture(_ seats: [EdgeWaitQueue.Seat], actions: [FfiNotifyAction]) {
        guard capturing, DemoUsage.isActive, WindowSnapshot.directory != nil else { return }
        waits.accept(actions, now: ProcessInfo.processInfo.systemUptime)
        reconcileWaits(seats)
    }

    func receiveWaits(_ actions: [FfiNotifyAction]) {
        guard isVisible, !capturing, !DemoUsage.isActive else { return }
        waits.accept(actions, now: ProcessInfo.processInfo.systemUptime)
        reconcileWaits(waitSeats())
        SessionRosterStore.shared.refresh()
    }

    private func waitSeats() -> [EdgeWaitQueue.Seat] {
        EdgeConversations.waitingRows(in: SessionRosterStore.shared.rows).compactMap { row in
            guard let pid = row.childPid else { return nil }
            return .init(id: row.id, pid: pid, directory: row.directory, provider: row.providerID, title: row.title)
        }
    }

    private func reconcileWaits(_ seats: [EdgeWaitQueue.Seat]) {
        let available = state.waitBanner != nil || (region == .outside && state.shown == nil &&
            hover.pending == nil && !state.lifted && state.expanded == nil && !state.rings.isEmpty)
        let fresh = waits.reconcile(waiting: seats, now: ProcessInfo.processInfo.systemUptime, available: available)
        guard let banner = waits.banner else { dismissWait(); return }
        if state.waitBanner != banner { state.waitBanner = banner }
        guard fresh else { return }
        waitTask?.cancel()
        waitTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.region == .outside else { return }
            self.dismissWait()
        }
    }

    func silenceWaits() { dismissWait(); waits = EdgeWaitQueue() }

    private func dismissWait() {
        guard state.waitBanner != nil else { return }
        waitTask?.cancel()
        waitTask = nil
        waits.dismiss()
        state.waitBanner = nil
        stopFollowing()
        region = .outside
    }

    private func activateWait(_ banner: EdgeWaitQueue.Banner) {
        guard state.waitBanner == banner, !DemoUsage.isActive, WindowSnapshot.directory == nil else { return }
        reconcileWaits(waitSeats())
        guard waits.banner == banner, let seat = banner.seats.first else { return }
        if banner.seats.count > 1 {
            expand(state.rings.count)
            state.picker?.filter = .waiting
        } else if let row = SessionRosterStore.shared.rows.first(where: { $0.id == seat.id }) {
            resetHover()
            SessionTableCell.focusSession(row)
        }
    }

    /// Re-reads the stores whenever one the strip draws from changes.
    private func observe() {
        guard !observing else { return }
        observing = true
        track()
    }

    private func track() {
        withObservationTracking {
            _ = SettingsStore.shared.languageOverride
            _ = EdgeStripStore.rings(showUsed: SettingsStore.shared.displayMode == .used)
            _ = SessionRosterStore.shared.rows
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.isVisible else { self?.observing = false; return }
                self.refresh()
                self.track()
            }
        }
    }

    private func makePanel() -> EdgeStripPanel {
        let panel = EdgeStripPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        // Join each Space on the chosen display without joining Mission Control's window animation.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.hasShadow = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.onKey = { [weak self] in self?.keyDown($0) ?? false }
        panel.onBlur = { [weak self] in self?.state.keyboardIndex = nil }
        state.dismiss = { [weak self] in self?.resetHover() }
        state.activateWait = { [weak self] in self?.activateWait($0) }
        panel.onLift = { [weak self] lifted in
            if lifted { self?.resetHover() }
            self?.state.lifted = lifted
        }
        panel.layout = { [state] in state.layout }
        panel.onDrag = { [weak self] point, grip, release in
            self?.drag(to: point, grip: grip, release: release)
        }
        let host = EdgeStripTrackingHost(rootView: EdgeStripView(state: state, onClick: { [weak self, weak panel] i in
            guard let self, let panel, !panel.dragging else { return }
            if self.state.expanded == i { self.resetHover() }
            else { self.expand(i) }
        }, onDetail: { [weak self] in self?.detail($0, $1) }))
        host.sizingOptions = []
        host.onPointer = { [weak self] in self?.pointerMoved($0) }
        panel.contentView = host
        return panel
    }

    private func drag(to point: NSPoint, grip: EdgeStripPlacement.Grip, release: Bool) {
        guard let panel, let destination = placement.target(at: point, previous: state.layout.edge, release: release)
        else { if release, let panel { place(panel) }; return }
        let layout = state.geometry(for: destination.edge ?? state.layout.edge)
        let area = destination.screen.visibleFrame
        let fraction = grip.fraction(at: point, in: area, layout: layout)
        if release {
            placement.drop(on: destination.screen, edge: layout.edge, fraction: fraction)
        } else {
            let frame = destination.edge == nil ? grip.freeFrame(at: point, layout: layout)
                : layout.frame(in: area, fraction: fraction)
            apply(layout, frame: frame, to: panel)
        }
    }

    /// A drag owns the frame until release, even across reading updates.
    private func place(_ panel: EdgeStripPanel) {
        guard !panel.dragging, !state.rings.isEmpty, let screen = placement.screen else { return }
        var layout = state.geometry(for: placement.edge)
        let base = layout.frame(in: screen.visibleFrame, fraction: placement.fraction)
        let columns = Set(ConversationPicker.sources.map { $0.providerID ?? "" }).count
        let frame = layout.reserveDetails(in: screen.visibleFrame, frame: base, columns: columns)
        apply(layout, frame: frame, to: panel)
    }

    private func apply(_ layout: EdgeDockLayout, frame: NSRect, to panel: EdgeStripPanel) {
        if state.layout != layout { state.layout = layout }
        if panel.frame != frame { panel.setFrame(frame, display: true, animate: false) }
    }

    func togglePin(_ index: Int) {
        guard let panel, !panel.dragging, !state.rings.isEmpty,
              (0...state.rings.count).contains(index) else { return }
        if !capturing { panel.makeKey() }
        state.keyboardIndex = nil
        send(.ringClicked(ring: UInt8(index)))
    }

    private func closeDetails() {
        if let outsidePress { NSEvent.removeMonitor(outsidePress); self.outsidePress = nil }
        if let localPress { NSEvent.removeMonitor(localPress); self.localPress = nil }
        state.expanded = nil
        state.account = nil
    }

    func expand(_ index: Int, account: String? = nil) {
        guard let panel, !panel.dragging else { return }
        guard !state.rings.isEmpty, (0...state.rings.count).contains(index) else { return }
        dismissWait()
        // Change the destination in one transaction. Never retract the outline
        // between a hover preview and a click, or between two selected icons.
        closeDetails()
        timer?.invalidate()
        timer = nil
        stopFollowing()
        state.keyboardIndex = nil
        state.account = account
        state.expanded = index
        hover = FfiEdgeHoverState(shown: UInt8(index), pinned: UInt8(index), pending: nil)
        state.shown = index
        state.pinned = index
        updateViewing()
        if capturing && WindowSnapshot.directory != nil { return }
        panel.makeKey()
        let presses: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsidePress = NSEvent.addGlobalMonitorForEvents(matching: presses) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetHover() }
        }
        localPress = NSEvent.addLocalMonitorForEvents(matching: presses) { [weak self, weak panel] event in
            MainActor.assumeIsolated {
                if event.window !== panel, panel?.attachedSheet == nil,
                   event.window?.parent !== panel { self?.resetHover() }
            }
            return event
        }
    }

    func detail(_ provider: String?, _ account: String?) {
        let index = provider.flatMap { id in state.rings.firstIndex { $0.providerID == id } }
        if provider != nil && index == nil { return }
        expand(index ?? state.rings.count, account: account)
    }

    private func keyDown(_ event: NSEvent) -> Bool {
        if let text = panel?.firstResponder as? NSTextView, text.hasMarkedText() { return false }
        if state.expanded != nil, state.picker?.handleKey(event) == true { return true }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              !state.rings.isEmpty else { return false }
        if let banner = state.waitBanner {
            switch event.keyCode {
            case 36, 76, 49: activateWait(banner); return true
            case 53: dismissWait(); return true
            case 48, 123, 124, 125, 126: dismissWait()
            default: return false
            }
        }
        if state.expanded != nil {
            if event.keyCode == 53 { resetHover(); return true }
            if let picker = state.picker, event.keyCode == 125 || event.keyCode == 126 {
                picker.move(event.keyCode == 125 ? 1 : -1)
                return true
            }
            return false
        }
        let count = state.rings.count
        let index = state.keyboardIndex ?? state.shown ?? 0
        switch event.keyCode {
        case 48, 123, 124, 125, 126:
            let backwards = event.keyCode == 123 || event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
            let next = (index + (backwards ? count : 1)) % (count + 1)
            state.keyboardIndex = next
            send(.ringEntered(ring: UInt8(next)))
            send(.openTimerFired)
        case 49:
            if !event.isARepeat {
                if index == count { expand(index) } else { send(.ringClicked(ring: UInt8(index))) }
            }
        case 36, 76:
            detail(index < count ? state.rings[index].providerID : nil, nil)
        case 53:
            if let pinned = hover.pinned {
                resetHover()
                state.keyboardIndex = Int(pinned)
            } else {
                resetHover()
                // Let AppKit return key status to the previous window, then show without taking it.
                panel?.orderOut(nil)
                panel?.orderFrontRegardless()
            }
        default: return false
        }
        return true
    }

    private func updateViewing() {
        // Pinning changes interaction only. Keep the same rows, filters and scroll position.
        let showPicker = isVisible && state.replyShown
        if showPicker && state.picker == nil {
            let roster = SessionRosterStore.shared
            state.picker = ConversationPicker(rows: ConversationPicker.sources, dismiss: state.dismiss)
            roster.beginViewing()
        } else if !showPicker && state.picker != nil {
            SessionRosterStore.shared.endViewing()
            state.picker = nil
        }
        let visible = isVisible && state.shown.flatMap { i in
            state.rings.indices.contains(i) ? state.rings[i].providerID : nil
        } == "pool"
        guard viewingLoad != visible else { return }
        viewingLoad = visible
        OverlayApp.edgeLoadViewing(visible)
    }

    // MARK: Hover

    func send(_ event: FfiEdgeHoverEvent) {
        let step = edgeHoverStep(state: hover, event: event)
        hover = step.state
        state.shown = hover.shown.map(Int.init)
        state.pinned = hover.pinned.map(Int.init)
        updateViewing()
        timer?.invalidate()
        switch step.wait {
        case .cancel: timer = nil
        case .open(let ms): timer = fire(ms, .openTimerFired)
        case .close(let ms): timer = fire(ms, .closeTimerFired)
        }
        if hover.shown == nil, hover.pending == nil, region == .outside { stopFollowing() }
    }

    private func fire(_ ms: UInt32, _ event: FfiEdgeHoverEvent) -> Timer {
        Timer.scheduledTimer(withTimeInterval: Double(ms) / 1000, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(event) }
        }
    }

    /// Where the pointer is, in the strip's own terms; only a change of region is an event.
    func pointerMoved(_ screenPoint: NSPoint, replay: Bool = false) {
        if capturing && WindowSnapshot.directory != nil && !replay { return }
        guard state.expanded == nil, let panel, isVisible, !panel.dragging, !state.rings.isEmpty else { return }
        let layout = state.layout
        let point = NSPoint(x: screenPoint.x - panel.frame.minX, y: panel.frame.maxY - screenPoint.y)
        var now: Region = .outside
        if layout.orb().contains(point) {
            now = .orb
        } else if layout.strip.contains(point) {
            if let i = state.rings.indices.first(where: { layout.ring($0).contains(point) }) { now = .ring(i) }
            else { now = .strip }
        } else if let card = state.openFrame, layout.hoverArea(card).contains(point) {
            now = .card
        }
        guard now != region else { return }
        if state.waitBanner != nil {
            if now == .card || now == .strip {
                region = now
                follow()
                return
            }
            dismissWait()
        }
        region = now
        state.keyboardIndex = nil
        switch now {
        case .ring(let i):
            follow()
            // A diagonal trip to the first row can briefly cross the neighbouring icon.
            let enter = FfiEdgeHoverEvent.ringEntered(ring: UInt8(i))
            if state.picker != nil {
                timer?.invalidate()
                timer = fire(90, enter)
            } else { send(enter) }
        case .orb: follow(); send(.ringEntered(ring: UInt8(state.rings.count)))
        case .card, .strip: send(.pointerStays)
        case .outside: send(.pointerLeft)
        }
    }

    private func follow() {
        guard globalMonitor == nil, !capturing else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            let p = NSEvent.mouseLocation
            Task { @MainActor in self?.pointerMoved(p) }
        }
    }

    private func stopFollowing() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        globalMonitor = nil
    }
}
