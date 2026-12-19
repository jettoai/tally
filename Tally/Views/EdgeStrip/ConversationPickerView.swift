import SwiftUI

private struct ProviderScrollKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private extension EnvironmentValues {
    var providerViewport: CGFloat? {
        get { self[ProviderScrollKey.self] }
        set { self[ProviderScrollKey.self] = newValue }
    }
}

private struct ProjectColumn: ViewModifier {
    @Environment(\.providerViewport) private var viewport
    let waiting: Bool
    var fullRow = false
    var header = false

    @ViewBuilder func body(content: Content) -> some View {
        if let viewport {
            content.padding(.trailing, header ? 66 : 0)
                .frame(width: fullRow ? viewport : nil)
                .frame(maxHeight: .infinity)
                .background(EdgePalette.bad.opacity(waiting ? 0.095 : 0))
                .background(EdgePalette.ink)
                .contentShape(Rectangle())
                .visualEffect { view, proxy in
                    view.offset(x: max(0, -proxy.frame(in: .named("providerGrid")).minX))
                }
                .zIndex(1)
        } else { content }
    }
}

private extension View {
    func fixedProjectColumn(waiting: Bool = false) -> some View { modifier(ProjectColumn(waiting: waiting)) }
}

struct ConversationPickerView: View {
    @Bindable var picker: ConversationPicker
    let pinned: Bool
    let pin: () -> Void
    @FocusState private var searching: Bool
    @State private var over: String?
    @State private var firstColumn = 0

    var body: some View {
        VStack(spacing: 4) {
            header
            GeometryReader { viewport in
                let content = picker.width - 24
                if content > viewport.size.width {
                    scrollingTable(width: content, viewport: viewport.size)
                } else {
                    table
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .foregroundStyle(EdgePalette.primary)
        .onHover { inside in
            picker.holding = inside
            if !inside && pinned { picker.refresh(ConversationPicker.sources, keepSeats: false) }
        }
        .onChange(of: ConversationPicker.sources) { _, rows in
            picker.refresh(rows, keepSeats: picker.holding || !pinned)
        }
    }

    private func scrollingTable(width: CGFloat, viewport: CGSize) -> some View {
        let columns = picker.board.columns
        let step = columnWidth + 4
        let distance = width - viewport.width
        let hidden = max(0, min(columns.count - 1, Int(ceil(distance / step))))
        let visible = columns.count - hidden
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                table.frame(width: width, height: viewport.height)
                    .onGeometryChange(for: Int.self) { geometry in
                        let x = -geometry.frame(in: .named("providerGrid")).minX
                        // Anchors align at the trailing edge, even when the first step is partial.
                        return x <= 0.5 ? 0 : min(hidden, max(0, hidden - Int(((distance - x) / step).rounded())))
                    } action: { firstColumn = $0 }
            }
            .coordinateSpace(name: "providerGrid")
            .environment(\.providerViewport, viewport.width)
            .overlay(alignment: .topLeading) {
                HStack(spacing: 2) {
                    ForEach([-1, 1], id: \.self) { direction in
                        let start = firstColumn + direction
                        let target = start + visible - 1
                        let enabled = (0...hidden).contains(start) && columns.indices.contains(target)
                        Button {
                            guard enabled else { return }
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                proxy.scrollTo("column-" + columns[target].id, anchor: .trailing)
                            }
                        } label: {
                            Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 28, height: 26).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(!enabled)
                        .opacity(enabled ? 1 : 0.3)
                        .help(enabled ? ProviderCatalog.displayName(for: columns[direction < 0 ? start : target].id) : "")
                    }
                }.background(EdgePalette.primary.opacity(0.075), in: Capsule()).padding(.leading, 88)
            }
            .onChange(of: picker.selected) { _, id in
                guard let id, let row = picker.byID[id],
                      let index = columns.firstIndex(where: { $0.id == (row.providerID ?? "") }) else { return }
                if index < firstColumn || index >= firstColumn + visible {
                    proxy.scrollTo("column-" + columns[index].id, anchor: .trailing)
                }
            }
        }
    }

    private var table: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                HStack(spacing: 6) {
                    Text(L("Projects"))
                    Text(verbatim: String(picker.board.projects)).monospacedDigit()
                }
                .lineLimit(1).minimumScaleFactor(0.75)
                .padding(.leading, 10).frame(maxWidth: .infinity, alignment: .leading)
                .modifier(ProjectColumn(waiting: false, header: true))
                ForEach(picker.board.columns, id: \.id) { item in
                    column(item.id, item.count).id("column-" + item.id)
                }
            }
            .font(.system(size: 12, weight: .semibold)).foregroundStyle(EdgePalette.secondary)
            .frame(height: 26)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(picker.board.rows, id: \.key) { group in
                            project(group).id(group.key)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .overlay {
                    if picker.board.rows.isEmpty {
                        Text(picker.board.sessions == 0 ? L("No supervised sessions are running") : L("No matches"))
                            .foregroundStyle(EdgePalette.secondary)
                    }
                }
                .onChange(of: picker.selected) { _, id in if let id { proxy.scrollTo(id) } }
                .onChange(of: picker.expanded) { _, key in
                    guard let key, let group = picker.board.rows.first(where: {
                        !$0.expandedIDs(key).isEmpty
                    }) else { return }
                    proxy.scrollTo(group.key)
                }
                .onChange(of: picker.query) { _, _ in if let key = picker.board.rows.first?.key { proxy.scrollTo(key, anchor: .top) } }
                .onChange(of: picker.provider) { _, _ in if let key = picker.board.rows.first?.key { proxy.scrollTo(key, anchor: .top) } }
                .onChange(of: picker.filter) { _, _ in if let key = picker.board.rows.first?.key { proxy.scrollTo(key, anchor: .top) } }
            }
        }
    }

    private func column(_ id: String, _ count: UInt32) -> some View {
        let active = picker.provider == id
        return Button { picker.provider = active ? nil : id } label: {
            HStack(spacing: 5) {
                ProviderIconView(providerID: id, size: 16, tintOverride: EdgePalette.identity(id))
                Text(verbatim: id.isEmpty ? L("Unknown") : ProviderCatalog.displayName(for: id)).lineLimit(1).minimumScaleFactor(0.8)
                Text(verbatim: String(count)).monospacedDigit().foregroundStyle(EdgePalette.primary)
            }
            .frame(width: columnWidth, height: 26)
            .background(EdgePalette.identity(id).opacity(active ? 0.16 : 0), in: Capsule())
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    private var columnWidth: CGFloat { ConversationPicker.columnWidth }

    @ViewBuilder private func project(_ group: FfiPickerProject) -> some View {
        let rows = group.ids.compactMap { picker.byID[$0] }
        let waiting = rows.filter { $0.state == .blocked }
        let first = rows.first
        let name = first?.title ?? ""
        let sameName = picker.board.rows.contains { other in
            other.key != group.key && other.ids.first.flatMap { picker.byID[$0]?.title } == name
        }
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name.isEmpty ? "#\(first?.id ?? "")" : name)
                        .font(.system(size: 13, weight: .semibold)).truncationMode(.middle)
                    if sameName, let directory = first?.directory {
                        Text(verbatim: (directory as NSString).deletingLastPathComponent)
                            .font(.system(size: 10)).truncationMode(.head).foregroundStyle(EdgePalette.secondary)
                    } else if let oldest = waiting.compactMap(\.since).min() {
                        Text(SessionTableCell.age(oldest)).font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(EdgePalette.bad)
                    }
                }
                .lineLimit(1).padding(.leading, 10).frame(maxWidth: .infinity, alignment: .leading)
                .fixedProjectColumn(waiting: !waiting.isEmpty)
                ForEach(picker.board.columns, id: \.id) { item in
                    cell(group, item.id, group.cells[item.id] ?? [])
                }
            }
            .frame(height: ConversationPicker.rowHeight)
            .background(EdgePalette.bad.opacity(waiting.isEmpty ? 0 : 0.095), in: RoundedRectangle(cornerRadius: 11))
            ForEach(group.expandedIDs(picker.expanded), id: \.self) { id in
                if let row = picker.byID[id] {
                    line(row, sub: ConversationPicker.subtitle(row), duplicate: true)
                        .modifier(ProjectColumn(waiting: false, fullRow: true))
                        .frame(maxWidth: .infinity, alignment: .leading).id(id)
                }
            }
        }
        .overlay(alignment: .bottom) { Divider().padding(.horizontal, 8).opacity(0.4) }
    }

    @ViewBuilder private func cell(_ group: FfiPickerProject, _ provider: String, _ ids: [String]) -> some View {
        let rows = ids.compactMap { picker.byID[$0] }
        if let row = rows.first {
            let key = group.key + ":" + provider
            let multiple = rows.count > 1
            let expanded = picker.expanded == key
            let active = over == key || expanded || (!multiple && picker.selected == row.id)
            let lead = rows.first(where: { $0.state == .blocked }) ?? rows.first(where: { $0.state == .working }) ?? row
            let status = status(lead)
            let same = rows.filter { $0.state == lead.state }.count
            let quantity = same == rows.count ? "×\(rows.count)" : "\(same)/\(rows.count)"
            Button {
                if multiple {
                    picker.selected = nil
                    picker.expanded = expanded ? nil : key
                } else { picker.choose(row) }
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(status.1).frame(width: 6, height: 6)
                    Text(status.0).lineLimit(1).minimumScaleFactor(0.8)
                    if multiple {
                        Text(verbatim: quantity).monospacedDigit().fixedSize()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9))
                    }
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(status.1)
                .frame(width: columnWidth, height: ConversationPicker.rowHeight)
                .background(EdgePalette.primary.opacity(active ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .id(multiple ? key : row.id)
            .onHover { entered in
                if entered { over = key } else if over == key { over = nil }
            }
            .accessibilityLabel([row.title, ProviderCatalog.displayName(for: provider), status.0, multiple ? quantity : ""].joined(separator: ", "))
        } else {
            Text(verbatim: "—").foregroundStyle(EdgePalette.secondary.opacity(0.4)).frame(width: columnWidth)
        }
    }

    @Namespace private var tabs
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var header: some View {
        HStack(spacing: 7) {
            if picker.searchOpen {
                HStack(spacing: 6) {
                    Button { picker.endSearch() } label: {
                        Image(systemName: "chevron.left").frame(width: 30, height: 32).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(L("Back"))
                    TextField(L("Search projects, agents or accounts"), text: $picker.query)
                        .textFieldStyle(.plain).focused($searching).font(.system(size: 13))
                        .onAppear { if pinned, WindowSnapshot.directory == nil { searching = true } }
                        .onSubmit { picker.submit() }
                    if !picker.query.isEmpty {
                        Button { picker.query = ""; searching = true } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 28, height: 30)
                        }.buttonStyle(.plain).accessibilityLabel(L("Clear search"))
                    }
                }
                .padding(.horizontal, 5)
                .background(EdgePalette.primary.opacity(0.09), in: Capsule())
            } else {
                HStack(spacing: 0) {
                    filter(.all, L("All"), picker.board.sessions)
                    filter(.waiting, L("Awaiting reply"), picker.board.waiting)
                    filter(.working, L("working"), picker.board.running)
                }
                .padding(2)
                .frame(maxWidth: 304)
                .background(EdgePalette.primary.opacity(0.075), in: Capsule())
                .overlay { Capsule().strokeBorder(EdgePalette.primary.opacity(0.07), lineWidth: 0.5) }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: picker.filter)
                if picker.width > 408 { Spacer(minLength: 0) }
                Button {
                    if !pinned { pin() }
                    picker.searchOpen = true
                } label: {
                    Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium))
                        .frame(width: 30, height: 30).background(EdgePalette.primary.opacity(0.075), in: Circle())
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(L("Search projects, agents or accounts"))
            }
            EdgeDismissButton(dismiss: picker.dismiss)
        }
        .padding(.horizontal, 3).frame(height: 32)
    }

    private func filter(_ value: ConversationPicker.Filter, _ label: String, _ count: UInt32) -> some View {
        let active = picker.filter == value
        let accent = value == .waiting ? EdgePalette.bad : EdgePalette.identity("codex")
        return Button {
            if value == .all { picker.provider = nil }
            picker.filter = active ? .all : value
        } label: {
            HStack(spacing: 5) {
                Text(label).lineLimit(1).minimumScaleFactor(0.75)
                Text(verbatim: String(count)).monospacedDigit()
                    .foregroundStyle(value != .all && count > 0 ? accent : EdgePalette.secondary)
            }
            .font(.system(size: 12, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? EdgePalette.primary : EdgePalette.secondary)
            .frame(maxWidth: .infinity).frame(height: 28)
            .background {
                if active {
                    Capsule().fill(EdgePalette.primary.opacity(0.15)).matchedGeometryEffect(id: "filter", in: tabs)
                }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    private func status(_ row: ConversationPicker.Row) -> (String, Color) {
        switch row.state {
        case .blocked: (L("Awaiting reply"), EdgePalette.bad)
        case .working: (L("working"), EdgePalette.identity("codex"))
        case .idle: (L("Idle"), EdgePalette.secondary)
        case .sleeping: (L("Asleep"), EdgePalette.secondary)
        case .unknown: (L("Unknown"), EdgePalette.secondary)
        }
    }

    private func line(_ row: ConversationPicker.Row, sub: String, duplicate: Bool) -> some View {
        let active = (picker.selected ?? over) == row.id
        let status = status(row)
        return Button { picker.choose(row) } label: {
            HStack(spacing: 10) {
                if let id = row.providerID {
                    ProviderIconView(providerID: id, size: 22, tintOverride: EdgePalette.identity(id))
                        .frame(width: 27)
                } else { Image(systemName: "terminal").frame(width: 27) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.title.isEmpty ? "#\(row.id)" : row.title)
                        .font(.system(size: 13.5, weight: .semibold)).truncationMode(.middle)
                    HStack(spacing: 4) {
                        Text(verbatim: sub)
                        if duplicate { Text(verbatim: "#\(row.id)").fixedSize() }
                    }.font(.system(size: 11)).foregroundStyle(EdgePalette.secondary)
                }
                Spacer(minLength: 2)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(status.0).foregroundStyle(status.1).font(.system(size: 12, weight: .medium))
                    if let since = row.since {
                        Text(SessionTableCell.age(since)).font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(EdgePalette.secondary)
                    }
                }.fixedSize()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(EdgePalette.secondary).opacity(active ? 1 : 0.48)
            }.lineLimit(1).padding(.horizontal, 11)
                .frame(maxWidth: .infinity).frame(height: 48)
                .background(EdgePalette.primary.opacity(active ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 11))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { entered in
            if entered { over = row.id } else if over == row.id { over = nil }
        }
        .onContinuousHover { phase in
            if case .active = phase, picker.selected != nil { picker.selected = nil }
        }
        .accessibilityHint(L("Click to bring its terminal to the front"))
    }
}
