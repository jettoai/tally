import AppKit

// THE USAGE PANEL FLOATS ONLY WHILE PINNED (B-1056). A dev launch with `-TallyPanelCapture` showed
// the panel without pinning it and it still floated over every other app, because the panel was
// built at `.floating` once and nothing ever read the pin. The level is now one function of the pin
// (`PanelPinLevel`), applied on every way the panel comes on screen and on unpin.
@MainActor func checkPanelPinLevel() {
    _ = NSApplication.shared
    checkStripDrag()
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    PanelPinLevel.apply(to: panel, pinned: false)
    check("an unpinned panel (a capture launch) stands at the normal level", panel.level == .normal)
    PanelPinLevel.apply(to: panel, pinned: true)
    check("pinning it raises it to floating", panel.level == .floating)
    PanelPinLevel.apply(to: panel, pinned: false)
    check("unpinning it puts it back to the normal level", panel.level == .normal)
    PanelPinLevel.apply(to: panel, pinned: false)
    check("showing it again while unpinned keeps it normal", panel.level == .normal)

    // And the panel controller asks that function on every path that puts the panel up, with no
    // level of its own: a literal `.floating` there is the bug this suite exists for.
    let source = code(of: "Tally/MenuBar/PinnedPanelController.swift")
    func body(_ signature: String) -> String { functionBody(signature, in: source) }
    let apply = "applyPinLevel()"
    check("the panel controller never sets a level of its own",
          !source.contains("level = .floating") && !source.contains("level = .normal"))
    check("…its level is the pin setting's answer",
          body("func applyPinLevel()").contains(
              "PanelPinLevel.apply(to: panel, pinned: SettingsStore.shared.isUsagePanelPinned)"))
    check("…asked every time the panel is shown (launch restore, capture launch, pin hand-off)",
          body("func show(atTopLeft topLeft: CGPoint?, showing page: SurfacePage? = nil)").contains(apply))
    check("…and every time the status item summons it",
          body("func summon(onScreenOf anchor: CGRect?)").contains(apply))
    let commands = code(of: "Tally/MenuBar/StatusItemCommands.swift")
    check("unpinning re-reads the level on the panel that is up",
          functionBody("static func unpin()", in: commands).contains("PinnedPanelController.shared.applyPinLevel()"))
    // An unpin asked of a panel that was never pinned (a capture launch shows it unpinned) must still
    // hide it. A guard that returned early there left the close button and "Unpin window" dead.
    let unpinBody = functionBody("static func unpin()", in: commands)
    check("unpinning hides the panel whether or not it was pinned",
          !unpinBody.contains("guard")
              && unpinBody.contains("            PinnedPanelController.shared.applyPinLevel()\n        }\n        PinnedPanelController.shared.hide()"))
}

@MainActor private func checkStripDrag() {
    check("the picker grows by one provider column without shrinking the project label",
          [1, 2, 3, 5, 7].map { EdgeDockLayout.pickerWidth(columns: $0) } == [352, 408, 524, 756, 988])
    let card = FfiEdgeCard(width: 232, top: 16, bottom: 162, rowHeight: 20)
    let placement = EdgeStripPlacement()
    var drops = 0
    placement.begin(capture: true) { drops += 1 }
    defer { placement.end() }
    let start = EdgeDockLayout(edge: .right, count: 3, cards: [card])
    let frame = start.frame(in: CGRect(x: 0, y: 0, width: 2048, height: 1122), fraction: 0.5)
    let initial = NSPoint(x: frame.maxX - 22, y: frame.maxY - 45)
    guard let grip = EdgeStripPlacement.Grip(point: initial, frame: frame, layout: start) else {
        check("can grab the first ring", false)
        return
    }
    check("the transparent card area cannot start a drag",
          EdgeStripPlacement.Grip(point: NSPoint(x: frame.minX + 15, y: initial.y), frame: frame, layout: start) == nil)
    for point in [NSPoint(x: 2019, y: 500), NSPoint(x: 2060, y: 520),
                  NSPoint(x: 2600, y: -52), NSPoint(x: 1710, y: 1580)] {
        let free = grip.freeFrame(at: point, layout: start)
        check("drag keeps the grabbed pixel under the pointer at \(point)",
              free.maxX - 22 == point.x && free.maxY - 45 == point.y)
    }
    for (i, screen) in NSScreen.screens.enumerated() {
        let area = screen.visibleFrame
        let destinations: [(FfiDockEdge, CGPoint, NSRectEdge)] = [
            (.top, CGPoint(x: area.midX, y: area.maxY - 10), .minY),
            (.left, CGPoint(x: area.minX + 10, y: area.midY), .maxX),
            (.bottom, CGPoint(x: area.midX, y: area.minY + 10), .maxY),
            (.right, CGPoint(x: area.maxX - 10, y: area.midY), .minX)
        ]
        for (edge, point, inward) in destinations {
            let id = "display \(i) \(edge)"
            let preview = placement.target(at: point, previous: placement.edge, release: false)
            check("\(id) turns before release without a drop", preview?.edge == edge && preview?.screen.frame == screen.frame)
            let layout = EdgeDockLayout(edge: edge, count: 3, cards: [card])
            let fraction = grip.fraction(at: point, in: area, layout: layout)
            let before = drops
            placement.drop(on: screen, edge: edge, fraction: fraction)
            check("\(id) keeps the selected screen and edge", placement.screen?.frame == screen.frame &&
                  placement.edge == edge && drops == before + 1 && near(placement.fraction, fraction))
            let window = layout.frame(in: area, fraction: fraction)
            for position in [0.0, 0.5, 1.0] {
                var expanded = layout
                let base = layout.frame(in: area, fraction: position)
                let host = expanded.reserveDetails(in: area, frame: base)
                let local = CGRect(origin: .zero, size: host.size)
                let title = "\(id) at \(position)"
                for columns in [1, 3, 5, 7] {
                    var grid = layout
                    let panel = grid.reserveDetails(in: area, frame: base, columns: columns)
                    let card = grid.detail(at: 3, width: EdgeDockLayout.pickerWidth(columns: columns), height: 470)
                    let room = area.width - (grid.horizontal ? 2 * EdgeStripMetrics.top : grid.strip.width)
                    check("\(title) fits \(columns) providers with the terminal anchored",
                          area.contains(panel) && CGRect(origin: .zero, size: panel.size).contains(card) &&
                          grid.screenRect(grid.orb(), in: panel) == layout.screenRect(layout.orb(), in: base) &&
                          card.width == min(room, EdgeDockLayout.pickerWidth(columns: min(5, columns))))
                }
                check("\(title) keeps the terminal fixed on the chosen display",
                      area.contains(host) && expanded.screenRect(expanded.orb(), in: host) == layout.screenRect(layout.orb(), in: base))
                for (index, width, height) in [(0, 444.0, 306.0), (2, 444.0, 254.0), (3, 408.0, 470.0), (3, 408.0, 128.0)] {
                    let rect = expanded.detail(at: index, width: width, height: height)
                    if index == 3 {
                        let orb = expanded.orb()
                        let bridge = expanded.hoverArea(rect)
                        check("\(title) the pointer can travel from the terminal to the first or last row",
                              [rect.minY + 97, rect.maxY - 31].allSatisfy { y in
                            (0...40).allSatisfy { step in
                                let t = CGFloat(step) / 40
                                let p = CGPoint(x: orb.midX + (rect.midX - orb.midX) * t, y: orb.midY + (y - orb.midY) * t)
                                return expanded.strip.contains(p) || bridge.contains(p)
                            }
                        })
                    }
                    let opened = EdgeOutline(edge: edge, rings: 3, shift: expanded.shift, card: rect)
                    let path = opened.path(in: local)
                    if !expanded.horizontal && index == 3 {
                        let rest = EdgeOutline(edge: edge, rings: 3, shift: expanded.shift)
                        let initial = rest.path(in: local).boundingRect
                        check("\(title) the picker grows along both axes without a full-height first frame",
                              (1..<20).allSatisfy { step in
                            var shape = rest
                            let t = Double(step) / 20
                            var delta = opened.animatableData - rest.animatableData
                            delta.scale(by: t)
                            shape.animatableData += delta
                            let extent = shape.path(in: local).boundingRect
                            let height = initial.height + (path.boundingRect.height - initial.height) * t
                            return near(extent.height, height) && near(extent.width, initial.width + rect.width * t)
                        })
                    }
                    let icon = index == 3 ? expanded.orb() : expanded.ring(index)
                    check("\(title) detail \(index) joins the icon without clipping",
                          local.contains(path.boundingRect) && local.contains(rect) && !rect.intersects(expanded.strip)
                          && path.contains(CGPoint(x: rect.midX, y: rect.midY))
                          && path.contains(CGPoint(x: icon.midX, y: icon.midY)))
                }
            }
            let reply = layout.orb()
            // A short bottom-aligned card still exercises the end curve independently of the full picker.
            let hint = layout.card(FfiEdgeCard(width: 149, top: EdgeStripMetrics.bodyBottom(rings: 3),
                                               bottom: EdgeStripMetrics.stripEnd(rings: 3), rowHeight: 16))
            let bounds = CGRect(origin: .zero, size: layout.size)
            check("\(id) reply occupies the last full cell without covering a meter",
                  layout.strip.contains(reply) &&
                  (edge.horizontal ? reply.height == layout.strip.height : reply.width == layout.strip.width) &&
                  (0..<3).allSatisfy { !reply.intersects(layout.ring($0)) })
            let leading = edge.horizontal ? layout.ring(0).midX - layout.strip.minX : layout.ring(0).midY - layout.strip.minY
            let trailing = edge.horizontal ? layout.strip.maxX - reply.midX : layout.strip.maxY - reply.midY
            check("\(id) outer icons are equally inset beyond the inward curves",
                  leading == 29 && trailing == leading && (edge.horizontal ? reply.width : reply.height) == 42)
            check("\(id) short end card follows the dock without covering any shortcut",
                  bounds.contains(hint) && !hint.intersects(layout.strip) &&
                  (edge.horizontal ? hint.midX == layout.strip.midX && hint.width > layout.strip.width :
                   hint.maxY == layout.strip.maxY && hint.minY == reply.minY))
            let outline = EdgeOutline(edge: edge, rings: 3, shift: layout.shift).path(in: bounds)
            let depth = edge.horizontal ? layout.strip.height : layout.strip.width
            func sample(_ along: CGFloat, _ inward: CGFloat) -> CGPoint {
                switch edge {
                case .top: CGPoint(x: along, y: inward)
                case .bottom: CGPoint(x: along, y: bounds.maxY - inward)
                case .left: CGPoint(x: inward, y: along)
                case .right: CGPoint(x: bounds.maxX - inward, y: along)
                }
            }
            check("\(id) symmetric notch has flared lips and rounded inner corners",
                  bounds.contains(outline.boundingRect) && [1.0, -1.0].allSatisfy { sign in
                      let end = layout.centre + sign * 88
                      return outline.contains(sample(end + sign * 5, 1)) &&
                          !outline.contains(sample(end - sign * 4, depth - 3)) &&
                          outline.contains(sample(end - sign * 21, depth - 3))
                  })
            let cardFrame = layout.card(card)
            if edge.horizontal {
                let centred = [cardFrame, hint].allSatisfy { frame in
                    frame.midX == layout.strip.midX && frame.minX >= 16 && bounds.maxX - frame.maxX >= 16 &&
                        layout.hoverArea(frame).contains(sample(frame.minX + 1, depth - 2))
                }
                check("\(id) both lips fit beside the widened root and hover follows its span", centred)
                let grab = NSPoint(x: window.minX + layout.ring(0).midX, y: window.maxY - layout.ring(0).midY)
                let reverse = EdgeStripPlacement.Grip(point: grab, frame: window, layout: layout)
                let turned = reverse?.freeFrame(at: grab, layout: start)
                check("\(id) turning a wide horizontal strip keeps the original ring under the cursor",
                      turned.map { near($0.maxY - start.ring(0).midY, grab.y, 0.51) } == true)
            } else {
                // Vertical cards retain a curved join even for a 3pt offset.
                let startAlong = layout.strip.minY
                var nearlyFlush = EdgeOutline(edge: edge, rings: 3, shift: layout.shift, card: cardFrame)
                nearlyFlush.first = startAlong + 3
                let shoulder = nearlyFlush.path(in: bounds)
                check("\(id) nearly level edges keep a broad tangent through the join",
                      !shoulder.contains(sample(startAlong + 0.5, depth - 6)) &&
                      shoulder.contains(sample(startAlong + 2.9, depth + 6)))
                let middle = layout.card(FfiEdgeCard(width: 212, top: 45, bottom: 121, rowHeight: 16))
                let open = EdgeOutline(edge: edge, rings: 3, card: middle)
                let closed = EdgeOutline(edge: edge, rings: 3)
                check("\(id) a short card emerges only beside its own row", (1...40).allSatisfy { tick in
                    var shape = closed
                    var delta = open.animatableData - closed.animatableData
                    delta.scale(by: Double(tick) / 40)
                    shape.animatableData += delta
                    let path = shape.path(in: bounds)
                    let front = depth + shape.reach - 0.5
                    return path.contains(sample(middle.midY, front)) &&
                        !path.contains(sample(middle.maxY + 4, front)) &&
                        !path.contains(sample(middle.minY - 4, front))
                })
                // Seven account rows leave only 20pt to the end of the strip.
                let tall = layout.card(FfiEdgeCard(width: 222, top: 16, bottom: 172, rowHeight: 16))
                check("\(id) tall cards fill the last partial corner and keep it hoverable",
                      tall.maxY == layout.strip.maxY &&
                      layout.hoverArea(tall).contains(sample(layout.strip.maxY - 1, depth + 20)))
                for panel in [hint, tall, middle] {
                    let shape = EdgeOutline(edge: edge, rings: 3, card: panel)
                    let path = shape.path(in: bounds)
                    let front = depth + panel.width
                    check("\(id) the two exposed corners mirror each other for \(panel)", (1...28).allSatisfy { y in
                        (1...28).allSatisfy { x in
                            path.contains(sample(panel.minY + CGFloat(y), front - CGFloat(x))) ==
                                path.contains(sample(panel.maxY - CGFloat(y), front - CGFloat(x)))
                        }
                    })
                }
                let full = EdgeOutline(edge: edge, rings: 3, card: tall)
                check("\(id) the lower edge unfolds without a second bend", (0...40).allSatisfy { tick in
                    var shape = closed
                    var delta = full.animatableData - closed.animatableData
                    delta.scale(by: Double(tick) / 40)
                    shape.animatableData += delta
                    let path = shape.path(in: bounds)
                    return stride(from: 16.0, through: depth + shape.reach - 28, by: 2).allSatisfy { d in
                        path.contains(sample(layout.strip.maxY - 1, d)) &&
                            !path.contains(sample(layout.strip.maxY + 1, d))
                    }
                })
            }
            check("\(id) pointer enters the card immediately past the strip",
                  cardFrame.contains(sample(45, depth + 0.5)) && bounds.contains(cardFrame))
            for (panel, extendsEnd) in [(cardFrame, false), (hint, true)] {
                let open = EdgeOutline(edge: edge, rings: 3, shift: layout.shift, card: panel)
                let closed = EdgeOutline(edge: edge, rings: 3, shift: layout.shift)
                let distance = edge.horizontal ? panel.height : panel.width
                let along = edge.horizontal ? panel.midX : panel.midY
                let mid = min(max(along, 45 + layout.shift), 163 + layout.shift)
                let connected = (0...40).allSatisfy { tick in
                    let t = CGFloat(tick) / 40
                    var shape = closed
                    var delta = open.animatableData - closed.animatableData
                    delta.scale(by: Double(t))
                    shape.animatableData += delta
                    let path = shape.path(in: bounds)
                    if edge.horizontal {
                        // No waist between the root and the content, even mid-animation.
                        let span = layout.strip.width + (panel.width - layout.strip.width) * t
                        for sign: CGFloat in [-1, 1] {
                            let wall = layout.centre + sign * span / 2
                            for d in stride(from: 16.0, through: depth + distance * t - 28, by: 2) {
                                if !path.contains(sample(wall - sign, d)) || path.contains(sample(wall + sign, d)) { return false }
                            }
                        }
                    } else if extendsEnd {
                        // The entire original outer curve must translate with the label.
                        let end = edge.horizontal ? layout.strip.maxX : layout.strip.maxY
                        for inset: CGFloat in [1, 4, 9, 15, 21] {
                            for d in stride(from: 16.0, through: depth, by: 2) {
                                let a = sample(end - inset, d)
                                let b = sample(end - inset, d + distance * t)
                                if outline.contains(a) != path.contains(b) { return false }
                            }
                        }
                    }
                    let axis: CGFloat
                    if extendsEnd && !edge.horizontal {
                        if path.contains(sample(layout.ring(2).midY, depth + 0.5)) { return false }
                        axis = reply.midY
                    } else {
                        axis = layout.centre + (mid - layout.centre) * t
                    }
                    return bounds.contains(path.cgPath.boundingBoxOfPath) &&
                        path.contains(sample(axis, depth + distance * t - 0.25)) &&
                        !path.contains(sample(axis, depth + distance * t + 0.25)) &&
                        (0...10).allSatisfy { path.contains(sample(axis, depth - 1 + (distance * t) * CGFloat($0) / 10)) }
                }
                check("\(id) extension stays connected from the face through each animation step for \(panel)", connected)
            }
            let seam = edge.horizontal ? CGPoint(x: reply.minX, y: reply.midY) : CGPoint(x: reply.midX, y: reply.minY)
            check("\(id) the strip is continuous through the reply shortcut",
                  outline.contains(seam) && outline.contains(CGPoint(x: reply.midX, y: reply.midY)))
            if edge == .top {
                check("\(id) compact menu-bar strip keeps all three meters clear of the reply shortcut",
                      window.maxY == area.maxY && layout.strip.height == 32 && layout.strip.width == 176 &&
                      reply.height == layout.strip.height && layout.strip.contains(reply) &&
                      (0..<3).allSatisfy { layout.strip.contains(layout.ring($0)) && !layout.ring($0).intersects(reply) })
                check("\(id) the compact card grows from the menu-bar notch",
                      cardFrame.minY == layout.strip.maxY)
            } else {
                check("\(id) fits the three icon-only cells and reply button", edge == .bottom ?
                      layout.strip.size == CGSize(width: 176, height: 44) :
                      layout.strip.size == CGSize(width: 44, height: 176))
            }
            let first = layout.screenRect(layout.ring(0), in: window)
            check("\(id) keeps the grip along the edge", edge.horizontal ? first.minX <= point.x && first.maxX >= point.x :
                  near(first.midY, point.y, 0.51))
            let details = layout.screenRect(cardFrame, in: window)
            check("\(id) card and reply remain inside, facing inward", edge.inward == inward &&
                  area.contains(details) && !cardFrame.intersects(layout.strip) &&
                  area.contains(layout.screenRect(layout.orb(), in: window)))
            let low = layout.frame(in: area, fraction: 0)
            let high = layout.frame(in: area, fraction: 1)
            check("\(id) slides along one axis between safe limits", area.contains(low) && area.contains(high) &&
                  (edge.horizontal ? low.minX < high.minX && low.minY == high.minY :
                    low.minY < high.minY && low.minX == high.minX))
        }
    }
    let strip = code(of: "Tally/MenuBar/EdgeStripController.swift")
    check("updates cannot reattach a drag and a drag cannot click a conversation",
          strip.contains("guard !panel.dragging, !state.rings.isEmpty") &&
          strip.contains("guard let panel, !panel.dragging else") &&
          code(of: "Tally/MenuBar/EdgeStripPanel.swift").contains("super.sendEvent(event)\n        if event.type == .leftMouseUp { endPress(at: NSEvent.mouseLocation) }"))
}

/// The text between a function's signature and its closing brace at four-space indent.
func functionBody(_ signature: String, in source: String) -> String {
    guard let start = source.range(of: signature),
          let end = source.range(of: "\n    }\n", range: start.upperBound ..< source.endIndex)
    else { return "" }
    return String(source[start.upperBound ..< end.lowerBound])
}
