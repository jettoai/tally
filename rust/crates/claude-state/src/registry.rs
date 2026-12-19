use crate::Registry;

/// Parse one `sessions/<pid>.json`. `None` when the file cannot speak for a window: not JSON (a
/// half-written file), no `pid`, or no `status`. A readable record with any status is a reading;
/// the judge decides what an unknown status means. `statusUpdatedAt` is epoch milliseconds.
pub fn parse_registry(text: &str, observed_at: f64) -> Option<Registry> {
    let value: serde_json::Value = serde_json::from_str(text).ok()?;
    let object = value.as_object()?;
    let pid = u32::try_from(object.get("pid")?.as_u64()?).ok()?;
    let status = object.get("status")?.as_str()?.to_string();
    let text_field = |key: &str| object.get(key).and_then(|v| v.as_str()).map(str::to_string);
    Some(Registry {
        pid,
        status,
        status_updated_at: object.get("statusUpdatedAt").and_then(|v| v.as_f64()).map(|ms| ms / 1000.0),
        waiting_for: text_field("waitingFor"),
        version: text_field("version"),
        observed_at,
    })
}
