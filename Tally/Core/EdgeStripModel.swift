import Foundation

/// One line of a hover card: an account (or, for a private build, a machine).
struct EdgeRow: Identifiable, Equatable {
    var id: String
    var name: String
    var tag: String?
    var level: FfiEdgeLevel?
    /// The displayed figure 0...100 the bar fills to; nil draws the empty track.
    var bar: Double?
    var figure: String
    /// Takes the place of the bar and the figure ("Login expired").
    var note: String?
    var severity: MetricSeverity = .unknown
    var tagLevel: FfiEdgeLevel? = nil
}

struct EdgeCard: Equatable {
    var title: String
    var subtitle: String
    var rows: [EdgeRow]
    var rest: String?
    var runsDry: String?
    /// Width of the name column when rows carry a plan tag, so the tags line up; nil lets names size themselves.
    var nameColumn: Double?
    var layout: FfiEdgeCard
}

struct EdgeRing: Identifiable, Equatable {
    var id: String
    var providerID: String
    var name: String
    var figure: String
    /// 0...1, nil leaves the bare track.
    var arc: Double?
    var attention: Bool
    var card: EdgeCard
    var spoken: String
    /// Time at which this reading changes even if the source has not published another one.
    var refreshAt: Date? = nil
    var severity: MetricSeverity = .unknown
    var attentionLevel: FfiEdgeLevel? = nil
}
