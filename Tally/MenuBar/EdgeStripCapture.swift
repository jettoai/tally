import AppKit

extension EdgeStripController {
    /// `-TallyEdgeStripCapture rest|claude|codex|pool` (Dev or demo): the strip with that card held
    /// open, so it can be photographed without moving the pointer.
    func showForCapture(_ mode: String) {
        capturing = true
        let parts = mode.split(separator: "-", maxSplits: 1)
        let action = parts.last.map(String.init) ?? mode
        captureMode = action
        captureRequest = action
        show()
        if parts.count == 2, let screen = placement.screen {
            let edge: FfiDockEdge = switch parts[0] {
            case "top": .top
            case "bottom": .bottom
            case "left": .left
            default: .right
            }
            placement.drop(on: screen, edge: edge, fraction: 0.5)
        }
        if let panel { PinnedStripMenu.showForCaptureIfAsked(in: panel) }
        if (DemoUsage.isActive || ["ink", "hover", "grid"].contains(action)), WindowSnapshot.directory != nil {
            captureInteraction(action)
        }
    }

    // The reply shortcut is the last cell in the same Rust hover and pin state machine.
    private func showReply() {
        send(.ringEntered(ring: UInt8(state.rings.count)))
        send(.openTimerFired)
    }

    /// Exercise the same transitions as pointer entry and detail selection in a demo snapshot.
    /// Events stay in this process. No cursor movement or changes to the saved pin.
    private func captureInteraction(_ mode: String) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, self.capturing, !self.state.rings.isEmpty else { return }
            switch mode {
            case "alert", "alerts":
                guard DemoUsage.isActive else { return }
                let seats = Array([
                    EdgeWaitQueue.Seat(id: "a", pid: 1, directory: nil, provider: "claude", title: "atlas"),
                    EdgeWaitQueue.Seat(id: "b", pid: 2, directory: nil, provider: "codex", title: "beacon")
                ].prefix(mode == "alert" ? 1 : 2))
                self.previewForCapture(seats, actions: seats.map {
                    .post(id: $0.id, kind: "permission", project: $0.title, directory: nil, childPid: UInt32($0.pid))
                })
            case "ink", "hover", "grid", "overflow":
                guard let panel = self.panel, let dir = WindowSnapshot.directory else { return }
                func save(_ results: [String]) async {
                    let text = results.joined(separator: ","), url = dir.appendingPathComponent("interaction.txt")
                    await Task.detached(priority: .utility) { try? text.write(to: url, atomically: true, encoding: .utf8) }.value
                }
                @MainActor func click(_ rect: CGRect) async {
                    let p = NSPoint(x: rect.midX, y: panel.frame.height - rect.midY)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        guard let event = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return }
                        NSApp.postEvent(event, atStart: false)
                    }
                    try? await Task.sleep(for: .milliseconds(340))
                }
                var results: [String] = []
                if mode == "overflow" {
                    self.showReply()
                    try? await Task.sleep(for: .milliseconds(450))
                    guard let frame = self.state.openFrame else { return }
                    let next = CGRect(x: frame.minX + 144, y: frame.minY + 61, width: 1, height: 1)
                    await click(next)
                    await click(next)
                    let last = CGRect(x: frame.maxX - 68, y: frame.minY + 61, width: 1, height: 1)
                    await click(last)
                    if let id = self.state.picker?.provider { results.append(id) }
                    await click(last)
                    await click(last.offsetBy(dx: 0, dy: 36))
                    if self.state.picker?.expanded?.hasSuffix(":omega") == true { results.append("inline") }
                    await save(results)
                    return
                }
                @MainActor func target(_ frame: CGRect, codex: Bool, row: Int? = nil) -> CGRect {
                    let column = ConversationPicker.columnWidth
                    let x = frame.maxX - 12 - column / 2 - (codex ? 0 : column + 4)
                    let y = row.map { ConversationPicker.rowStart + (CGFloat($0) + 0.5) * ConversationPicker.rowHeight } ?? 61
                    return CGRect(x: x, y: frame.minY + y, width: 1, height: 1)
                }
                if mode == "grid" {
                    self.showReply()
                    try? await Task.sleep(for: .milliseconds(300))
                    guard let picker = self.state.picker, let frame = self.state.openFrame else { return }
                    for codex in [false, true] {
                        await click(target(frame, codex: codex))
                        let id = codex ? "codex" : "claude"
                        let count = picker.board.columns.first(where: { $0.id == id })?.count ?? 0
                        if picker.matches.count == Int(count), picker.matches.allSatisfy({ $0.providerID == id }) {
                            results.append(id)
                        }
                    }
                    await click(target(frame, codex: true))
                    if picker.provider == nil { results.append("all") }
                    await click(CGRect(x: frame.maxX - 67, y: frame.minY + 28, width: 1, height: 1))
                    if picker.searchOpen, self.state.replyPinned { results.append("search") }
                    if let group = picker.board.rows.first(where: { $0.cells.values.contains(where: { $0.count > 1 }) }),
                       let first = group.ids.first, let name = picker.byID[first]?.title {
                        picker.query = name
                        try? await Task.sleep(for: .milliseconds(260))
                        if let frame = self.state.openFrame, let i = picker.board.rows.firstIndex(where: { $0.key == group.key }) {
                            await click(target(frame, codex: (group.cells["claude"]?.count ?? 0) <= 1, row: i))
                            if picker.expanded != nil { results.append("inline") }
                        }
                    }
                    await save(results)
                    return
                }
                if mode == "hover" {
                    @MainActor func move(_ rect: CGRect) async {
                        let pt = NSPoint(x: panel.frame.minX + rect.midX, y: panel.frame.maxY - rect.midY)
                        self.pointerMoved(pt, replay: true)
                        try? await Task.sleep(for: .milliseconds(195))
                    }
                    let orb = self.state.layout.orb()
                    let outside = CGRect(x: -10, y: -10, width: 1, height: 1)
                    let wasKey = panel.isKeyWindow
                    await move(orb)
                    if let picker = self.state.picker, let frame = self.state.openFrame, self.state.expanded == nil {
                        results.append("hover")
                        if wasKey == panel.isKeyWindow, !(panel.firstResponder is NSTextView) { results.append("no-focus") }
                        let neighbor = self.state.layout.ring(self.state.rings.count - 1)
                        self.pointerMoved(NSPoint(x: panel.frame.minX + neighbor.midX, y: panel.frame.maxY - neighbor.midY), replay: true)
                        await move(frame)
                        if self.state.picker === picker { results.append("cross") }
                        await move(outside)
                        if self.state.picker == nil { results.append("leave") }
                    }
                    await move(orb)
                    if let frame = self.state.openFrame, let picker = self.state.picker,
                       let i = picker.board.rows.prefix(10).firstIndex(where: { $0.cells["claude"]?.count == 1 || $0.cells["codex"]?.count == 1 }) {
                        await click(target(frame, codex: picker.board.rows[i].cells["claude"]?.count != 1, row: i))
                        if self.state.picker == nil { results.append("direct-row") }
                    }
                    await move(orb)
                    if let picker = self.state.picker, let frame = self.state.openFrame {
                        await click(CGRect(x: frame.minX + 164, y: frame.minY + 28, width: 1, height: 1))
                        await click(orb)
                        await move(outside)
                        if self.state.picker === picker, self.state.replyPinned, picker.filter == .waiting,
                           self.state.openFrame == frame { results.append("pin-in-place") }
                        await click(orb)
                        if self.state.picker == nil { results.append("close") }
                    }
                    await save(results)
                    return
                }
                for i in self.state.rings.indices {
                    await click(self.state.layout.ring(i))
                    if self.state.expanded == i { results.append(self.state.rings[i].providerID) }
                }
                await click(self.state.layout.orb())
                if let picker = self.state.picker, let frame = self.state.openFrame {
                    results.append("picker")
                    await click(CGRect(x: frame.minX + 164, y: frame.minY + 28, width: 1, height: 1))
                    if picker.filter == .waiting { results.append("filter") }
                    await click(CGRect(x: frame.minX + 60, y: frame.minY + 28, width: 1, height: 1))
                    if picker.filter == .all { results.append("all") }
                    if let last = picker.board.rows.last {
                        picker.move(-1)
                        try? await Task.sleep(for: .milliseconds(300))
                        let slot = min(picker.board.rows.count - 1, 9)
                        await click(target(frame, codex: last.cells["codex"] != nil, row: slot))
                        if self.state.picker == nil { results.append("row") }
                    }
                }
                await save(results)
            case "turn":
                guard let panel = self.panel, let area = self.placement.screen?.visibleFrame else { return }
                let start = self.state.layout.screenRect(self.state.layout.ring(0), in: panel.frame)
                panel.beginPress(at: NSPoint(x: start.midX, y: start.midY))
                let end = NSPoint(x: area.midX, y: area.maxY - 20)
                for point in [NSPoint(x: area.maxX - 28, y: area.maxY - 150),
                              NSPoint(x: area.maxX - 110, y: area.maxY - 21), end] {
                    panel.movePress(to: point)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                panel.endPress(at: end)
            case "drag":
                guard let panel = self.panel else { return }
                let start = NSPoint(x: panel.frame.maxX - EdgeStripMetrics.width / 2,
                                    y: panel.frame.maxY - EdgeStripMetrics.ringCenterY(0))
                panel.beginPress(at: start)
                for step in 1...40 {
                    panel.movePress(to: NSPoint(x: start.x - CGFloat(step * 8), y: start.y - CGFloat(step)))
                    try? await Task.sleep(for: .milliseconds(35))
                }
                try? await Task.sleep(for: .milliseconds(550))
                panel.endPress(at: start)
            case "pin":
                guard let i = self.state.rings.firstIndex(where: { $0.providerID == "codex" }) else { return }
                self.send(.ringClicked(ring: UInt8(i)))
                self.send(.pointerLeft)
            case "cycle", "flow":
                // Replay the first two providers in both directions, then
                // cross the load meter and leave through the reply shortcut.
                let indices = Array(self.state.rings.indices)
                let sequence = mode == "flow" ? Array(indices.prefix(2)) + indices : indices
                for i in sequence {
                    self.send(.ringEntered(ring: UInt8(i)))
                    try? await Task.sleep(for: .milliseconds(mode == "flow" ? 820 : 650))
                }
                if mode == "flow" {
                    self.showReply()
                    try? await Task.sleep(for: .milliseconds(1200))
                }
                self.send(.pointerLeft)
            case "picker": self.expand(self.state.rings.count)
            case "orb", "columns": self.showReply()
            case "sessions", "unpin":
                self.showReply()
                self.togglePin(self.state.rings.count)
                self.send(.pointerLeft)
                if mode == "unpin" {
                    try? await Task.sleep(for: .milliseconds(500))
                    self.togglePin(self.state.rings.count)
                    self.send(.pointerLeft)
                }
            case "account":
                if let ring = self.state.rings.first, let row = ring.card.rows.last {
                    self.detail(ring.providerID, row.id)
                }
            case "machines": self.detail("pool", nil)
            default: break
            }
        }
    }
}
