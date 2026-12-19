import SwiftUI

/// The two floating strips share a saved axis. The dock follows its screen edge.
struct PinnedStylePicker: View {
    @Binding var style: PinnedStyle
    @Binding var axis: PinnedAxis
    @State private var hovered: PinnedStyle?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TileGrid {
                ForEach(PinnedStyle.allCases, id: \.self) { tile($0) }
            }
            directionRow.frame(minHeight: PageSkeleton.inlineControlHeight, alignment: .leading)
        }
    }

    /// The names the cards and the strips' menu (`PinnedStripMenu`) both use.
    static func label(_ style: PinnedStyle) -> String {
        switch style {
        case .rings: L("Rings only")
        case .labeled: L("Labeled strip")
        case .full: L("Full panel")
        case .edge: L("Edge strip")
        }
    }

    static func label(_ axis: PinnedAxis) -> String {
        axis == .vertical ? L("Vertical") : L("Horizontal")
    }

    @ViewBuilder private var directionRow: some View {
        switch style {
        case .edge, .full:
            HStack(spacing: 8) {
                Image(systemName: style == .edge ? "arrow.up.and.down.and.arrow.left.and.right" : "pin")
                    .foregroundStyle(SettingsChrome.selection)
                Text(style == .edge
                     ? L("Drag to any screen edge. The strip turns automatically. Hover for details or click to pin.")
                     : L("Keep the full panel on screen and switch tabs at any time."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 13))
        case .rings, .labeled:
            HStack(spacing: 12) {
                Text(L("Direction")).font(.system(size: 13))
                NeutralSegmentedPicker(selection: $axis, options: PinnedAxis.allCases, size: .small) {
                    Self.label($0)
                }
                .accessibilityLabel(L("Direction"))
                Text(L("Applies to both strips.")).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }

    private func tile(_ option: PinnedStyle) -> some View {
        let selected = style == option
        return Button { style = option } label: {
            TileCard(selected: selected) {
                // 14 from the top and 12 from the bottom of the 96 high tile; the picture sits in the
                // 46 high band between them, the name 13 points on the bottom line.
                VStack(spacing: 0) {
                    glyph(option)
                        .frame(width: 78, height: 46, alignment: option == .edge ? .trailing : .center)
                        .background(Color.primary.opacity(0.055))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                        .padding(.top, 14)
                    Spacer(minLength: 0)
                    Text(Self.label(option))
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 12)
                }
                .frame(maxWidth: .infinity)
                .frame(height: PageSkeleton.tileHeight)
                .background(RoundedRectangle(cornerRadius: PageSkeleton.cornerRadius, style: .continuous)
                    .fill(SettingsChrome.selection.opacity(selected ? 0.08 : hovered == option ? 0.04 : 0)))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(SettingsChrome.selection)
                            .padding(9)
                    }
                }
            }
            .accentColor(SettingsChrome.selection)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = option } else if hovered == option { hovered = nil }
        }
        .accessibilityLabel(Self.label(option))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The strips turn with the direction row, so the picture shows what the choice will look like.
    @ViewBuilder
    private func glyph(_ option: PinnedStyle) -> some View {
        let vertical = axis == .vertical
        switch option {
        case .rings:
            board(vertical: vertical) {
                ForEach(0 ..< 3, id: \.self) { _ in ring }
            }
        case .labeled:
            // A vertical strip shows one account per line; a horizontal one fits three side by side.
            board(vertical: vertical) {
                ForEach(0 ..< 3, id: \.self) { _ in
                    HStack(spacing: 2) {
                        ring
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.35)).frame(width: 10, height: 3)
                    }
                }
            }
        case .edge:
            edgePreview
        case .full:
            VStack(spacing: 3) {
                ForEach(0 ..< 2, id: \.self) { i in
                    HStack(spacing: 4) {
                        ring
                        Capsule().fill(Color.primary.opacity(0.14)).frame(width: 28, height: 3)
                            .overlay(alignment: .leading) {
                                Capsule().fill(SettingsChrome.selection).frame(width: i == 0 ? 21 : 12)
                            }
                    }
                }
            }
            .padding(5).background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))
        }
    }

    private var edgePreview: some View {
        let dock = EdgeDockLayout(edge: .right, count: 3, cards: [])
        let scale = 46 / dock.size.height
        return ZStack(alignment: .topLeading) {
            EdgeOutline(edge: .right, rings: 3).fill(Color.black)
            ForEach(0 ..< 3, id: \.self) { index in
                let cell = dock.ring(index)
                Circle().trim(from: 0, to: [0.8, 0.42, 0.68][index])
                    .stroke(index == 1 ? Color.orange : Color.mint, lineWidth: 5)
                    .rotationEffect(.degrees(-90))
                    .frame(width: 23, height: 23)
                    .position(x: cell.midX, y: cell.midY)
            }
            Image(systemName: "terminal").font(.system(size: 24)).foregroundStyle(.white)
                .position(x: dock.orb().midX, y: dock.orb().midY)
        }
        .frame(width: dock.size.width, height: dock.size.height)
        .scaleEffect(scale)
        .frame(width: dock.size.width * scale, height: 46)
    }

    private var ring: some View {
        Circle().strokeBorder(Color.primary.opacity(0.16), lineWidth: 1.5).frame(width: 8, height: 8)
            .overlay(Circle().trim(from: 0, to: 0.7).stroke(SettingsChrome.selection, lineWidth: 1.5)
                .padding(0.75).rotationEffect(.degrees(-90)))
    }

    /// The strip's plate: 4 point padding, a 3 point gap, the thin side 14 for rings alone.
    @ViewBuilder
    private func board(vertical: Bool, @ViewBuilder _ content: () -> some View) -> some View {
        let plate = RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08))
        if vertical {
            VStack(spacing: 3) { content() }.padding(3).background(plate)
        } else {
            HStack(spacing: 3) { content() }.padding(3).background(plate)
        }
    }
}
