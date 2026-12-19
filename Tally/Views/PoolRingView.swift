import SwiftUI

/// A provider mark inside a quota arc. The same reading supplies the trailing total.
struct PoolRingView: View {
    private let size = PanelStyle.ringSize
    /// 0...1, the share of the ring that is drawn.
    var fraction: Double
    /// The state the ring is in; its arc, groove and figure all read the one meter palette.
    var severity: MetricSeverity
    /// The display value includes the percent sign when available.
    var figure: String
    var providerID: String
    var caption: String? = nil
    /// The groove is drawn dashed: the ring has no figure to show (a pool that cannot be combined).
    var dashed = false

    var body: some View {
        let width = PanelStyle.ringStroke
        let inset = width / 2 + 0.5
        ZStack {
            Circle().inset(by: inset)
                .stroke(severity.groove, style: StrokeStyle(lineWidth: width, dash: dashed ? [3, 4] : []))
            if fraction > 0 {
                Circle().inset(by: inset)
                    .trim(from: 0, to: min(1, fraction))
                    .stroke(severity.color, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            ProviderIconView(providerID: providerID, size: 20,
                             tintOverride: EdgePalette.identity(providerID))
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([figure, caption].compactMap { $0 }.joined(separator: " "))
    }

    var total: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(verbatim: figure)
                .font(PanelStyle.figure(25, .medium))
                .foregroundStyle(severity.figureInk ?? (severity == .exhausted ? PanelStyle.text2 : PanelStyle.text))
            if let caption {
                Text(caption).font(PanelStyle.font(10, 500)).foregroundStyle(PanelStyle.text2)
            }
        }
        .lineLimit(1)
        .accessibilityHidden(true)
        .fixedSize()
    }
}
