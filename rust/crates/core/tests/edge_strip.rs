//! The edge strip's rules, against numbers worked by hand from the design notes (not derived by
//! the code under test).
use tally_core::edge_strip::fold::{plan, Rest, RowIn};
use tally_core::edge_strip::hover::{step, Event, State, Wait};
use tally_core::edge_strip::placement::origin;
use tally_core::edge_strip::layout::{card, Input};
use tally_core::edge_strip::quota::{ring, Member, Reason};
use tally_core::edge_strip::Level;

fn acct(left: f64) -> Member {
    Member { weight: 1.0, weekly_left: Some(left), login_expired: false, stale: false }
}
const CLAUDE_NOW: [f64; 7] = [49.0, 17.0, 100.0, 100.0, 100.0, 75.0, 100.0];

#[test]
fn today_claude_is_77() {
    let m: Vec<Member> = CLAUDE_NOW.iter().map(|&v| acct(v)).collect();
    let r = ring(&m, false, false, false);
    assert_eq!((r.left, r.shown), (Some(77), Some(77))); // 541 / 7 = 77.28
    assert_eq!(r.lowest, Some(1));
}

#[test]
fn spoken_warning_identifies_the_lowest_fresh_account_in_either_mode() {
    let accounts = [Member { stale: true, ..acct(1.0) }, acct(11.0), acct(5.0), acct(5.0)];
    for used in [false, true] {
        assert_eq!(ring(&accounts, false, false, used).lowest, Some(2));
        assert_eq!(ring(&[acct(20.0)], false, false, used).lowest, None);
    }
}

#[test]
fn today_codex_is_78_by_weight() {
    let m = [Member { weight: 50.0, ..acct(78.0) }, acct(100.0)];
    assert_eq!(ring(&m, false, false, false).left, Some(78)); // 4000 / 51 = 78.43
}

#[test]
fn an_expired_login_with_a_fresh_reading_still_counts_like_the_panel() {
    let mut m: Vec<Member> = CLAUDE_NOW.iter().map(|&v| acct(v)).collect();
    m[3].login_expired = true; // one of the 100s, reading still fresh
    let r = ring(&m, false, false, false);
    assert_eq!(r.left, Some(77)); // 541 / 7, the same sum as without the flag
    assert!(r.reasons.contains(&Reason::LoginExpired)); // it turns the icon, not the sum
}

#[test]
fn a_held_over_reading_leaves_the_sum_and_rounds_half_up() {
    let mut m: Vec<Member> = CLAUDE_NOW.iter().map(|&v| acct(v)).collect();
    m[3].stale = true; // one of the 100s, held over
    m[3].login_expired = true; // and its login is gone: still out, the reading is what is stale
    let r = ring(&m, false, false, false);
    assert_eq!(r.left, Some(74)); // 441 / 6 = 73.5
    assert!(r.reasons.contains(&Reason::LoginExpired));
}

#[test]
fn used_mode_flips_the_figure_not_the_left() {
    let m: Vec<Member> = CLAUDE_NOW.iter().map(|&v| acct(v)).collect();
    let r = ring(&m, false, false, true);
    assert_eq!((r.left, r.shown), (Some(77), Some(23)));
}

#[test]
fn only_the_four_conditions_turn_the_icon() {
    let calm = [acct(62.0), acct(100.0)];
    assert!(!ring(&calm, false, false, false).attention);
    assert!(!ring(&[acct(20.0), acct(49.0)], false, false, false).attention); // 20..49 stays calm
    assert_eq!(ring(&[acct(19.0)], false, false, false).reasons, vec![Reason::LowAccount]);
    assert_eq!(ring(&calm, true, false, false).reasons, vec![Reason::RunsDry]);
    let mut expired = calm;
    expired[0].login_expired = true;
    assert_eq!(ring(&expired, false, false, false).reasons, vec![Reason::LoginExpired]);
}

#[test]
fn every_reason_is_listed_not_only_the_worst() {
    let mut m = [acct(12.0), acct(80.0)];
    m[1].login_expired = true;
    let r = ring(&m, true, false, false);
    assert_eq!(r.reasons, vec![Reason::RunsDry, Reason::LoginExpired, Reason::LowAccount]);
}

#[test]
fn unknown_weights_give_no_figure_instead_of_a_guess() {
    let r = ring(&[acct(50.0), acct(60.0)], true, true, false);
    assert_eq!((r.left, r.shown), (None, None));
    assert!(!r.reasons.contains(&Reason::RunsDry)); // no pace without weights
}

#[test]
fn all_stale_is_a_bare_track_with_the_icon_amber() {
    let mut m = [acct(50.0), acct(60.0)];
    m.iter_mut().for_each(|x| x.stale = true);
    let r = ring(&m, false, false, false);
    assert_eq!(r.left, None);
    assert_eq!(r.reasons, vec![Reason::NoFreshReading]);
    // a single stale member is not counted but does not turn the icon
    let mut one = [acct(50.0), acct(60.0)];
    one[0].stale = true;
    let r = ring(&one, false, false, false);
    assert_eq!((r.left, r.attention), (Some(60), false));
}

fn rows(vals: &[f64]) -> Vec<RowIn> {
    vals.iter().map(|&v| RowIn { left: Some(v), login_expired: false }).collect()
}

#[test]
fn twelve_accounts_fit_and_levels_follow_left() {
    let p = plan(&rows(&[12.0, 19.0, 20.0, 49.0, 50.0, 100.0, 5.0, 60.0, 70.0, 80.0, 90.0, 99.0]), 13, false);
    assert_eq!((p.rows.len(), p.rest), (12, None));
    let lv: Vec<_> = p.rows.iter().take(6).map(|r| r.level.unwrap()).collect();
    assert_eq!(lv, [Level::Critical, Level::Critical, Level::Warning, Level::Warning, Level::Normal, Level::Normal]);
}

#[test]
fn eighteen_accounts_keep_the_twelve_with_least_left_in_display_order() {
    // positions 0..5 are the six 100s, then twelve accounts with distinct figures
    let mut v = vec![100.0; 6];
    v.extend([30.0, 90.0, 8.0, 77.0, 45.0, 66.0, 21.0, 88.0, 55.0, 15.0, 70.0, 33.0]);
    let p = plan(&rows(&v), 13, false);
    assert_eq!(p.rows.len(), 12);
    let idx: Vec<usize> = p.rows.iter().map(|r| r.index).collect();
    assert!(idx.windows(2).all(|w| w[0] < w[1]), "display order kept");
    assert_eq!(p.rest, Some(Rest { count: 6, min: Some(100), max: Some(100) })); // "6 more, all 100%"
}

#[test]
fn an_expired_login_is_kept_before_anything_else_and_has_no_figure() {
    let mut r = rows(&[100.0; 14]);
    r[13] = RowIn { left: None, login_expired: true };
    let p = plan(&r, 13, false);
    let kept = p.rows.iter().find(|x| x.index == 13).expect("kept");
    assert_eq!((kept.level, kept.shown), (None, None));
    assert_eq!(p.rest.map(|x| x.count), Some(2));
}

#[test]
fn rest_in_used_mode_reports_used_figures() {
    let mut v = vec![10.0; 12];
    v.extend([100.0, 75.0]);
    let p = plan(&rows(&v), 13, true);
    assert_eq!(p.rest, Some(Rest { count: 2, min: Some(0), max: Some(25) }));
}

// Strip with three rings: T 16, centres 46 / 115 / 184, figure line 20, body bottom 230.
fn input(lines: usize, first: bool, centre: f64, bottom: f64) -> Input {
    Input { lines, strip_top: 16.0, strip_bottom: bottom, centre_y: centre, first_ring: first,
        name_width: 40.0, tag_width: 0.0, title_width: 40.0, subtitle_width: 70.0, name_cap: 60.0, who_cap: 92.0 }
}

#[test]
fn claude_card_hangs_from_the_top_and_codex_centres_on_its_ring() {
    let c = card(input(7, true, 56.0, 230.0));
    assert_eq!((c.top, c.bottom, c.row_height), (16.0, 172.0, 16.0)); // 33 + 16*7 + 11 = 156
    let x = card(input(2, false, 125.0, 230.0));
    assert_eq!((x.top, x.bottom), (87.0, 163.0)); // 125 - 38
}

#[test]
fn compact_middle_card_tracks_its_ring_before_the_pool() {
    // The old two-ended snap put the middle card below the last card.
    let pool = card(input(3, false, 121., 142.));
    for lines in 1..=4 {
        let middle = card(input(lines, false, 83., 142.));
        assert_eq!((middle.top + middle.bottom) / 2., 83.);
        assert!(middle.top + middle.bottom < pool.top + pool.bottom);
    }
}

#[test]
fn an_end_under_36_from_the_strip_end_snaps_flush() {
    // 3 rows (h 92) centred at 200 would end at 246 > 230: bottom snaps, top follows
    let c = card(input(3, false, 200.0, 230.0));
    assert_eq!((c.top, c.bottom), (138.0, 230.0));
    // 12 rows: h 236, taller than the 214 body, runs on past it
    let d = card(input(12, true, 56.0, 230.0));
    assert_eq!((d.top, d.bottom, d.row_height), (16.0, 252.0, 16.0));
}

#[test]
fn three_machine_pool_snaps_to_the_divider_without_an_empty_tail() {
    // Three 38pt rings. The pool is last and the reply cell starts at 142.
    let pool = card(input(3, false, 121., 142.));
    assert_eq!((pool.top, pool.bottom, pool.row_height), (44., 142., 18.));
    let first = card(input(3, true, 45., 142.));
    assert_eq!((first.top, first.bottom, first.row_height), (16., 114., 18.));
}

#[test]
fn fitting_cards_only_use_the_height_their_rows_can_fill() {
    for count in 1..=8 {
        let bottom = 28. + 38. * count as f64;
        for index in 0..count {
            let centre = 45. + 38. * index as f64;
            for lines in 1..=13 {
                let n = lines as f64;
                if 44. + n * 16. > bottom - 16. { continue }
                let c = card(input(lines, index == 0, centre, bottom));
                assert!((16.0..=18.0).contains(&c.row_height));
                assert!(c.top >= 16. && c.bottom <= bottom);
                assert!(c.top <= centre && centre <= c.bottom);
                let unused = c.bottom - c.top - 44. - c.row_height * n;
                assert!((0.0..n).contains(&unused), "rings={count} index={index} lines={lines}: {c:?}");
            }
        }
    }
}

#[test]
fn a_short_strip_lets_the_card_overhang_by_at_least_14() {
    // one ring: body bottom 92; 7 rows (h 156) from the top reaches 172
    let c = card(input(7, true, 56.0, 92.0));
    assert_eq!((c.top, c.bottom), (16.0, 172.0));
    // 3 rows (h 92) reaches 108, 16 past 92
    assert_eq!(card(input(3, true, 56.0, 92.0)).bottom, 108.0);
    // 2 rows (h 76) ends at 92, flush with the strip end
    assert_eq!(card(input(2, true, 56.0, 92.0)).bottom, 92.0);
    // 2 rows with body bottom 80: top 16 + 76 = 92 is 12 past, so it runs on to 80 + 14 = 94
    assert_eq!(card(input(2, true, 56.0, 80.0)).bottom, 94.0);
}

#[test]
fn width_is_the_wider_of_title_and_rows_rounded_to_even() {
    let c = card(input(7, true, 56.0, 230.0));
    // rows: 15 + who 52 + 4 + 56 + 4 + 30 + 11 = 172; title: 15 + 40 + 6 + 70 + 6 + 21 = 158
    assert_eq!(c.width, 172.0);
    let wide = Input { title_width: 60.0, subtitle_width: 83.0, ..input(7, true, 56.0, 230.0) };
    assert_eq!(card(wide).width, 192.0); // 15+60+6+83+6+21 = 191 -> 192
    // a 45 wide name plus a 20 wide tag: who = 45 + 5 + 20 + 1 = 71; rows = 15+71+4+56+4+30+11 = 191 -> 192
    let tagged = Input { tag_width: 20.0, name_width: 45.0, ..input(2, false, 125.0, 230.0) };
    assert_eq!(card(tagged).width, 192.0);
}

fn run(s: State, evs: &[Event]) -> (State, Wait) {
    evs.iter().fold((s, Wait::Cancel), |(s, _), &e| step(s, e))
}

#[test]
fn a_fast_sweep_across_three_rings_opens_only_the_last() {
    let (s, w) = run(State::default(), &[Event::RingEntered(0), Event::RingEntered(1), Event::RingEntered(2)]);
    assert_eq!((s.shown, s.pending, w), (None, Some(2), Wait::Open(24)));
    let (s, _) = run(s, &[Event::OpenTimerFired]);
    assert_eq!(s.shown, Some(2));
}

#[test]
fn an_open_strip_tracks_every_ring_without_a_second_dwell() {
    let mut s = State { shown: Some(0), ..State::default() };
    for ring in [1, 2, 3, 2, 1, 0] {
        let (next, wait) = step(s, Event::RingEntered(ring));
        assert_eq!((next.shown, next.pending, wait), (Some(ring), None, Wait::Cancel));
        s = next;
    }
}

#[test]
fn reentry_during_close_grace_previews_immediately_and_preserves_the_pin() {
    let (s, w) = run(State::default(), &[Event::RingClicked(0), Event::PointerLeft, Event::RingEntered(2)]);
    assert_eq!((s.shown, s.pinned, s.pending, w), (Some(2), Some(0), None, Wait::Cancel));
    assert_eq!(run(s, &[Event::PointerLeft, Event::CloseTimerFired]).0.shown, Some(0));
}

#[test]
fn leaving_closes_after_the_grace_and_returning_cancels() {
    let open = State { shown: Some(1), ..State::default() };
    let (s, w) = run(open, &[Event::PointerLeft]);
    assert_eq!((s.shown, w), (Some(1), Wait::Close(120)));
    assert_eq!(run(s, &[Event::CloseTimerFired]).0.shown, None);
    assert_eq!(run(s, &[Event::PointerStays]).1, Wait::Cancel); // the caller drops its timer
}

#[test]
fn a_click_pins_and_leaving_returns_to_the_pinned_card() {
    let (s, _) = run(State::default(), &[Event::RingClicked(0), Event::RingEntered(2), Event::OpenTimerFired]);
    assert_eq!((s.pinned, s.shown), (Some(0), Some(2)));
    assert_eq!(run(s, &[Event::PointerLeft, Event::CloseTimerFired]).0.shown, Some(0));
    assert_eq!(run(s, &[Event::RingClicked(0)]).0.pinned, None); // second click unpins
    assert_eq!(run(s, &[Event::Escape]).0, State::default());
}

#[test]
fn entering_the_open_ring_again_changes_nothing() {
    let open = State { shown: Some(1), ..State::default() };
    assert_eq!(run(open, &[Event::RingEntered(1)]), (open, Wait::Cancel));
}

#[test]
fn the_strip_follows_each_display_in_global_coordinates() {
    for (right, bottom, height, expected) in [
        (2048., 0., 1122., (1796., 420.)),
        (4608., 1152., 1440., (4356., 1731.)),
        (4608., -288., 1440., (4356., 291.)),
        (2048., 1152., 1152., (1796., 1587.)),
    ] {
        assert_eq!(origin(right, bottom, height, 252., 290., 149., 0.5), expected);
    }
}

#[test]
fn lower_left_strip_stays_west_of_the_shared_display_edge() {
    // Display 3 ends at x=2048. Display 4 starts there and extends 288pt below it.
    // A Space with a hidden menu bar changes the usable height, not the shared edge.
    for height in [1122., 1152., 1122.] {
        for width in [252., 290., 348.] {
            for fraction in [0., 0.5, 0.75, 1.] {
                let (x, y) = origin(2048., 0., height, width, 290., 149., fraction);
                assert_eq!(x + width, 2048.);
                assert!(x >= 0. && y >= 0. && y + 290. <= height);
            }
        }
    }
}

#[test]
fn a_short_strip_keeps_the_long_card_clear_of_the_dock() {
    let at = |fraction| origin(1920., 52., 1000., 252., 272., 80., fraction);
    assert_eq!(at(-1.), (1668., 52.));
    assert_eq!(at(0.75), (1668., 610.));
    assert_eq!(at(2.), (1668., 780.));
    assert_eq!(at(f64::NAN), at(0.5));
    assert_eq!(origin(0., -100., 200., 252., 272., 80., 0.5), (-252., -100.));
}

// The folded line carries a range only when every folded account has a reading; a missing one is
// never counted as 0%.
#[test]
fn rest_has_no_range_when_a_folded_account_has_no_reading() {
    let missing = RowIn { left: None, login_expired: false };
    let all_missing = vec![missing; 14];
    let mut one_missing = rows(&[60.0; 13]);
    one_missing.push(missing);
    for r in [&all_missing, &one_missing] {
        for show_used in [false, true] {
            let p = plan(r, 13, show_used);
            assert_eq!(p.rest, Some(Rest { count: 2, min: None, max: None }), "show_used={show_used}");
        }
    }
}

#[test]
fn rest_keeps_its_range_when_every_folded_account_reads_zero_percent() {
    let p = plan(&rows(&[0.0; 14]), 13, false);
    assert_eq!(p.rest, Some(Rest { count: 2, min: Some(0), max: Some(0) }));
    let p = plan(&rows(&[0.0; 14]), 13, true);
    assert_eq!(p.rest, Some(Rest { count: 2, min: Some(100), max: Some(100) }));
}

#[test]
fn unrounded_remaining_survives_display_modes_and_missing_readings() {
    for used in [false, true] {
        for left in [0.0, 0.4, 19.6, 49.6, 100.0] {
            let r = ring(&[acct(left)], false, false, used);
            assert_eq!(r.remaining, Some(left));
            let p = plan(&rows(&[left]), 2, used);
            assert_eq!(p.rows[0].remaining, Some(left));
        }
        let weighted = ring(&[acct(19.6), acct(49.6)], false, false, used).remaining.unwrap();
        assert!((weighted - 34.6).abs() < 1e-10);
        assert_eq!(ring(&[acct(19.6)], false, true, used).remaining, None);
        assert_eq!(ring(&[Member { stale: true, ..acct(19.6) }], false, false, used).remaining, None);
        assert_eq!(plan(&[RowIn { left: None, login_expired: true }], 2, used).rows[0].remaining, None);
    }
}

#[test]
fn dock_snap_edges_corners_and_local_coordinates() {
    use tally_core::edge_strip::placement::{snap, DockEdge::*};
    let at = |x, y, previous, release| snap(x, y, 1000., 800., previous, release);
    assert_eq!(at(20., 400., Right, false), Some(Left));
    assert_eq!(at(980., 400., Left, false), Some(Right));
    assert_eq!(at(500., 810., Left, false), Some(Top));
    assert_eq!(at(500., 20., Left, false), Some(Bottom));
    assert_eq!(at(500., 400., Right, false), None);
    assert_eq!(at(930., 400., Right, false), Some(Right));
    assert_eq!(at(919., 400., Right, false), None);
    assert_eq!(at(980., 790., Right, false), Some(Right));
    assert_eq!(at(980., 790., Right, true), Some(Right));
    assert_eq!(at(960., 790., Right, true), Some(Top));
    assert_eq!(at(980., 850., Top, false), Some(Top));
    assert_eq!(at(980., 850., Top, true), Some(Top));
    assert_eq!(at(980., -100., Bottom, false), Some(Bottom));
    assert_eq!(at(980., -100., Bottom, true), Some(Bottom));
    assert_eq!(at(960., 790., Right, false), Some(Top));
    assert_eq!(at(500., 400., Right, true), Some(Top));
    for (x, y, w, h) in [(f64::NAN, 0., 1000., 800.), (0., f64::INFINITY, 1000., 800.),
        (0., 0., 0., 800.), (0., 0., 1000., -1.)] {
        assert_eq!(snap(x, y, w, h, Right, true), None);
    }
    // Coordinates remain local regardless of the display's global origin.
    let global = (-1820., 530.);
    let screen_origin = (-1920., 50.);
    assert_eq!(at(global.0 - screen_origin.0, global.1 - screen_origin.1, Left, true), Some(Left));
}
