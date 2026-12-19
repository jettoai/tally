import Foundation

// The `--session-model` flag value (ResuperviseContract.swift spells the flag): the pinned pair, each
// axis with where it came from and when it was chosen (B-6067). Split out of that file for size.

/// The pinned pair as a flag value: one JSON object naming only the axes that are pinned, so a pin
/// on the model alone spells `{"model":"opus"}` rather than claiming an effort nobody chose. nil for
/// a pin that says nothing, which writes no flag - the same thing an unpinned session writes.
func encodeSessionModel(_ pin: SessionModelPin) -> String? {
    guard !pin.isEmpty else { return nil }
    var fields: [String: Any] = [:]
    // Each axis carries its source and when it was chosen, epoch seconds (B-6067); an absent one
    // writes nothing and reads as unknown.
    if let model = pin.model {
        fields["model"] = model
        fields["modelSource"] = pin.modelSource?.rawValue
        fields["modelSetAt"] = pin.modelSetAt
    }
    if let effort = pin.effort {
        fields["effort"] = effort
        fields["effortSource"] = pin.effortSource?.rawValue
        fields["effortSetAt"] = pin.effortSetAt
    }
    return encodeResuperviseFields(fields)
}

/// The pinned pair a previous build wrote, or none. Same standard of proof as the pending cap: a key
/// that is PRESENT but not a usable axis value discards the whole pin rather than half of it, since
/// half a pin is a session running one axis the user chose and one they did not. `isLaunchAxisValue`
/// is asked here as well as at the command, because this value crossed a process boundary and the
/// entrance check that refused it belongs to a build we cannot see (LaunchPin.swift). An empty
/// object, or one naming only keys this build has never heard of, is no pin at all.
func decodeSessionModel(_ raw: String) -> SessionModelPin? {
    guard let object = decodeResuperviseFields(raw) else { return nil }
    func axis(_ key: String) -> String?? {
        guard let value = object[key] else { return .some(nil) }
        guard let text = value as? String, isLaunchAxisValue(text) else { return nil }
        return .some(text)
    }
    guard let model = axis("model"), let effort = axis("effort") else { return nil }
    // An unknown source word reads as explicit and an unreadable time as unknown: the pin stays.
    let source = { (key: String) in (object[key] as? String).flatMap(PinSource.init(rawValue:)) }
    let setAt = { (key: String) in (object[key] as? Double).flatMap { $0.isFinite ? $0 : nil } }
    let pin = SessionModelPin(model: model, effort: effort,
                              modelSource: model == nil ? nil : source("modelSource"),
                              effortSource: effort == nil ? nil : source("effortSource"),
                              modelSetAt: model == nil ? nil : setAt("modelSetAt"),
                              effortSetAt: effort == nil ? nil : setAt("effortSetAt"))
    return pin.isEmpty ? nil : pin
}
