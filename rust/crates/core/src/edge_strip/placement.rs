//! A strip remembers its centre as a fraction of the usable display height. AppKit coordinates
//! increase upwards. Reserve room for the longest hover card, even with just one ring.

pub fn origin(
    right: f64,
    bottom: f64,
    height: f64,
    window_width: f64,
    window_height: f64,
    centre_from_top: f64,
    fraction: f64,
) -> (f64, f64) {
    let fraction = if fraction.is_finite() { fraction.clamp(0., 1.) } else { 0.5 };
    let offset = height * fraction + centre_from_top - window_height;
    (right - window_width, bottom + offset.clamp(0., (height - window_height).max(0.)))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DockEdge { Left, Right, Top, Bottom }

/// Coordinates are local to the visible screen, with the origin at its bottom left.
pub fn snap(x: f64, y: f64, width: f64, height: f64, previous: DockEdge, release: bool) -> Option<DockEdge> {
    if ![x, y, width, height].iter().all(|v| v.is_finite()) || width <= 0. || height <= 0. {
        return None;
    }
    let x = x.clamp(0., width);
    let y = y.clamp(0., height);
    let distances = [(DockEdge::Left, x), (DockEdge::Right, width - x),
        (DockEdge::Top, height - y), (DockEdge::Bottom, y)];
    if distances.iter().any(|(_, d)| !d.is_finite()) { return None; }
    let &(nearest, distance) = distances.iter().min_by(|a, b| a.1.total_cmp(&b.1)).unwrap();
    let previous_distance = distances.iter().find(|(edge, _)| *edge == previous).unwrap().1;
    if previous_distance <= 80. && previous_distance <= distance + 12. { return Some(previous); }
    if release || distance <= 55. { Some(nearest) } else { None }
}
