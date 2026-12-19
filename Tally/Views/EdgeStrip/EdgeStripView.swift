import SwiftUI
import AppKit

/// What the edge strip window shows. Observed by the controller's one `EdgeStripState`; the window's
/// size is the controller's alone, so nothing here reports a size or touches a window.
@MainActor @Observable
final class EdgeStripState {
    var rings: [EdgeRing] = []
    var shown: Int?
    var pinned: Int?
    var keyboardIndex: Int?
    var replyShown: Bool { shown == rings.count }
    var replyPinned: Bool { pinned == rings.count }
    var picker: ConversationPicker?
    var expanded: Int?
    var account: String?
    var dismiss: () -> Void = {}
    var waitBanner: EdgeWaitQueue.Banner?
    var activateWait: (EdgeWaitQueue.Banner) -> Void = { _ in }
    var lifted = false
    var waiting = 0
    var total = 0
    var orbDetail = ""
    var orbLabel: String {
        waiting > 0 ? EdgeConversations.countLabel(waiting: waiting, total: total) : L("AI conversations")
    }
    var layout = EdgeDockLayout(edge: .right, count: 0, cards: [])
    var openFrame: CGRect? {
        if waitBanner != nil && !lifted { return layout.detail(at: rings.count, width: 246, height: 62) }
        guard !lifted else { return nil }
        if let picker { return layout.detail(at: rings.count, width: picker.width, height: picker.height) }
        if let index = expanded {
            if rings.indices.contains(index) {
                let id = rings[index].providerID
                return layout.detail(at: index, width: id == "pool" ? 482 : 444, height: EdgeUsageDetail.height(for: id))
            }
        }
        guard let shown, rings.indices.contains(shown) else { return nil }
        return layout.card(rings[shown].card.layout)
    }
    func geometry(for edge: FfiDockEdge) -> EdgeDockLayout {
        EdgeDockLayout(edge: edge, count: rings.count, cards: rings.map(\.card.layout))
    }
}

struct EdgeStripView: View {
    var state: EdgeStripState
    var onClick: (Int) -> Void
    var onDetail: (String?, String?) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(state: EdgeStripState, onClick: @escaping (Int) -> Void, onDetail: @escaping (String?, String?) -> Void) {
        self.state = state
        self.onClick = onClick
        self.onDetail = onDetail
    }

    private typealias M = EdgeStripMetrics

    var body: some View {
        let n = state.rings.count
        let dock = state.layout
        let shown = state.shown.flatMap { state.rings.indices.contains($0) ? state.rings[$0] : nil }
        let target = state.lifted ? nil : shown
        let frame = state.openFrame
        let silhouette = EdgeOutline(edge: dock.edge, rings: n, shift: dock.shift, card: frame)
        let motion: Animation? = reduceMotion || state.lifted ? nil :
            .timingCurve(0.20, 0.50, 0.20, 1, duration: frame == nil ? 0.19 : 0.24)
        ZStack(alignment: .topLeading) {
            if state.lifted {
                RoundedRectangle(cornerRadius: M.stripCorner, style: .continuous)
                    .fill(EdgePalette.ink)
                    .overlay(RoundedRectangle(cornerRadius: M.stripCorner, style: .continuous)
                        .strokeBorder(EdgePalette.primary.opacity(0.28), lineWidth: 1))
                    .frame(width: dock.strip.width, height: dock.strip.height)
                    .offset(x: dock.strip.minX, y: dock.strip.minY)
            } else {
                silhouette.fill(EdgePalette.ink)
                    .animation(motion, value: frame)
            }
            ForEach(Array(state.rings.enumerated()), id: \.element.id) { i, ring in
                let cell = dock.ring(i)
                ringCell(ring, compact: dock.compact)
                    .overlay { if state.keyboardIndex == i { RoundedRectangle(cornerRadius: 8).stroke(EdgePalette.primary, lineWidth: 1) } }
                    .frame(width: cell.width, height: cell.height, alignment: .center)
                    .contentShape(Rectangle())
                    .background {
                        if state.expanded == i {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(EdgePalette.primary.opacity(0.12)).padding(2)
                        }
                    }
                    .offset(x: cell.minX, y: cell.minY)
                    .onTapGesture { onClick(i) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(ring.spoken)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { onClick(i) }
            }
            ZStack(alignment: .topLeading) {
                if let banner = state.waitBanner, let frame {
                    Button { state.activateWait(banner) } label: {
                        EdgeWaitLabel(banner: banner)
                            .frame(width: frame.width, height: frame.height)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .offset(x: frame.minX, y: frame.minY)
                    .transition(contentTransition)
                } else if let picker = state.picker, let frame {
                    ConversationPickerView(picker: picker, pinned: state.replyPinned, pin: { onDetail(nil, nil) })
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .transition(contentTransition)
                } else if let target, state.expanded != nil, let frame {
                    EdgeUsageDetail(ring: target, selected: state.account, dismiss: state.dismiss)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .id("expanded-" + target.id)
                        .transition(contentTransition)
                } else if let target, let frame {
                    rows(target)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .id(target.id)
                        .transition(contentTransition)
                }
            }
            .frame(width: dock.size.width, height: dock.size.height, alignment: .topLeading)
            .allowsHitTesting(frame != nil)
            .clipShape(silhouette)
            .animation(motion, value: frame)
            orb(dock)
        }
        .frame(width: dock.size.width, height: dock.size.height, alignment: .topLeading)
        .clipped()
    }

    // The shell leads, then the text settles over the last part of its travel.
    // Keep the fades disjoint even on a quick pass over several rings.
    private var contentTransition: AnyTransition {
        guard !reduceMotion, !state.lifted else { return .identity }
        let origin: CGSize = switch state.layout.edge {
        case .top: CGSize(width: 0, height: -4)
        case .bottom: CGSize(width: 0, height: 4)
        case .left: CGSize(width: -4, height: 0)
        case .right: CGSize(width: 4, height: 0)
        }
        let reveal = AnyTransition.opacity.combined(with: .offset(origin))
        return .asymmetric(insertion: reveal.animation(.easeInOut(duration: 0.10).delay(0.065)),
                           removal: .opacity.animation(.easeOut(duration: 0.04)))
    }

    private func rows(_ ring: EdgeRing) -> some View {
        EdgeRowsCard(ring: ring, pinned: state.pinned == state.shown, onDetail: { id in
            onDetail(ring.providerID, ring.providerID == "pool" ? nil : id)
        })
    }

    private func ringCell(_ ring: EdgeRing, compact: Bool) -> some View {
        let d: CGFloat = compact ? 22 : M.ringDiameter
        let line: CGFloat = compact ? 2 : M.ringLine
        let radius = (d - line) / 2
        // Round caps add one line width, so the dash is shortened by it: 77% reads as 77% on the ring.
        let cap = line / (2 * .pi * radius)
        return ZStack {
            Circle().stroke(EdgePalette.groove, lineWidth: line).frame(width: d - line, height: d - line)
            EdgeArc(progress: ring.arc ?? 0, cap: cap)
                .stroke(ring.severity.color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .frame(width: d - line, height: d - line)
                .rotationEffect(.degrees(-90))
            if ring.providerID == "pool" {
                Image(systemName: "desktopcomputer").font(.system(size: compact ? 10 : 13))
                    .foregroundStyle(EdgePalette.identity(ring.providerID))
            } else {
                ProviderIconView(providerID: ring.providerID, size: d * 0.43 * (ring.providerID == "claude" ? 1.04 : 1) / 0.8,
                                 tintOverride: EdgePalette.identity(ring.providerID))
            }
        }
        .frame(width: d, height: d)
        .overlay(alignment: .topTrailing) {
            if ring.attention {
                Circle().fill(ring.attentionLevel == .critical ? EdgePalette.bad : EdgePalette.warn)
                    .frame(width: compact ? 5 : 6, height: compact ? 5 : 6)
                    .background(Circle().fill(EdgePalette.ink).padding(-1.5))
                    .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.3), value: ring.arc)
    }

    private func orb(_ dock: EdgeDockLayout) -> some View {
        let rect = dock.orb()
        let diameter: CGFloat = dock.compact ? 22 : M.ringDiameter
        let dot: CGFloat = dock.compact ? 5 : 6
        return Image(systemName: "terminal")
            .font(.system(size: dock.compact ? 14 : 16))
            .foregroundStyle(state.waiting > 0 || state.replyShown ? EdgePalette.primary : EdgePalette.secondary)
            .frame(width: diameter, height: diameter)
            .overlay(alignment: .topTrailing) {
                if state.waiting > 0 || state.waitBanner != nil {
                    Circle().fill(EdgePalette.bad)
                        .frame(width: dot, height: dot)
                        .background(Circle().fill(EdgePalette.ink).padding(-1.5))
                }
            }
            .frame(width: rect.width, height: rect.height)
            .overlay(alignment: dock.horizontal ? .leading : .top) {
                Rectangle().fill(EdgePalette.groove)
                    .frame(width: dock.horizontal ? 1 : 18, height: dock.horizontal ? 18 : 1)
            }
            .overlay {
                if state.keyboardIndex == state.rings.count {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(EdgePalette.primary, lineWidth: 1).padding(3)
                }
            }
            .contentShape(Rectangle())
            .background {
                if state.replyPinned {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EdgePalette.primary.opacity(0.12)).padding(4)
                }
            }
            .offset(x: rect.minX, y: rect.minY)
            .onTapGesture { onClick(state.rings.count) }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onClick(state.rings.count) }
            .accessibilityLabel(state.orbLabel)
            .accessibilityValue(state.replyPinned ? L("Pinned") : state.orbDetail)
    }
}

private struct EdgeWaitLabel: View {
    let banner: EdgeWaitQueue.Banner

    var body: some View {
        let seats = banner.seats
        let single = seats.count == 1 ? seats.first : nil
        let groups = Dictionary(grouping: seats) { seat in
            seat.provider.map { ProviderCatalog.displayName(for: $0) } ?? L("AI conversations")
        }
        let projects = Set(seats.map { $0.directory ?? "session:" + $0.id })
        let prefix = projects.count == 1 ? (seats.first?.title ?? "") : L("Projects") + " " + String(projects.count)
        let summary = groups.keys.sorted().map { "\($0) ×\(groups[$0]?.count ?? 0)" }.joined(separator: " · ")
        HStack(spacing: 10) {
            if let provider = single?.provider {
                ProviderIconView(providerID: provider, size: 22, tintOverride: EdgePalette.identity(provider))
            } else {
                Image(systemName: "bubble.left.and.bubble.right.fill").foregroundStyle(EdgePalette.bad)
            }
            VStack(alignment: .leading, spacing: 3) {
                if let single {
                    let name = single.title.isEmpty ? "#\(single.id)" : single.title
                    let provider = single.provider.map { ProviderCatalog.displayName(for: $0) }
                    Text([name, provider].compactMap { $0 }.joined(separator: " · ")).truncationMode(.middle)
                    Text(banner.permission ? L("A permission prompt is waiting") : L("A question is waiting"))
                        .font(.system(size: 11)).foregroundStyle(EdgePalette.secondary)
                } else {
                    Text(String(format: L("%lld AI conversations waiting for a reply"), seats.count))
                    Text(verbatim: [prefix, summary].filter { !$0.isEmpty }.joined(separator: " · ")).font(.system(size: 11)).foregroundStyle(EdgePalette.secondary)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(EdgePalette.secondary)
        }
        .font(.system(size: 13, weight: .semibold)).foregroundStyle(EdgePalette.primary)
        .padding(.horizontal, 18)
    }
}

private struct EdgeArc: Shape {
    var progress: Double
    var cap: CGFloat
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard progress > 0 else { return Path() }
        let end = progress >= 1 ? 1 : cap / 2 + max(progress - cap, 0.0001)
        return Circle().trim(from: cap / 2, to: end).path(in: rect)
    }
}
