use super::*;

// Expected strings are what Foundation printed in the measurements behind this module.
#[test]
fn doubles_print_like_foundation() {
    assert_eq!(general_17(0.1), "0.10000000000000001");
    assert_eq!(general_17(1e-5), "1.0000000000000001e-05");
    assert_eq!(general_17(1e21), "1e+21");
    assert_eq!(general_17(-0.0), "-0");
    assert_eq!(swift_description(0.1), "0.1");
    assert_eq!(swift_description(1e16), "1e+16");
    assert_eq!(swift_description(100.0), "100");
    assert_eq!(swift_description(1e-5), "1e-05");
}

// Exponents beyond i32 or the measured range are refused, never guessed (debug builds
// used to overflow, and an unparsable exponent was read as 0). Foundation itself rejects
// these texts when reading, so only a unit test can pin them.
#[test]
fn out_of_range_exponents_are_refused() {
    for e in ["-2147483649", "-2147483648", "-2147483631", "2147483647", "2147483648", "-101", "118"] {
        let n = Number::parse(&format!("1.12345678901234567e{e}"));
        if let Some(n) = n {
            assert!(number_serialization(&n).is_err(), "e{e}");
            assert!(number_encoder(&n).is_err(), "e{e}");
        }
    }
}

#[test]
fn all_zero_decimals_print_as_zero_and_other_decimals_do_not() {
    for raw in ["0.000000000000000000", "-0.000000000000000000"] {
        let n = Number::parse(raw).unwrap();
        assert_eq!(number_serialization(&n).unwrap(), "0", "{raw}");
        assert_eq!(number_encoder(&n).unwrap(), "0", "{raw}");
    }
    let n = Number::parse("0.000000000000000001").unwrap();
    assert_ne!(number_serialization(&n).unwrap(), "0");
    assert!(number_encoder(&n).is_err());
}

// Foundation refuses `0.000000000000000000e-111` (power of ten -129), but all-zero decimals used
// to return 0 before any scale check. Our limit is +-100, tighter than Foundation's -128..=127.
#[test]
fn all_zero_decimals_obey_the_scale_limit_on_both_paths() {
    // 18 fraction digits: the power of ten is the exponent minus 18.
    for (e, written) in [("-82", true), ("-83", false), ("118", true), ("119", false), ("-110", false), ("-111", false)] {
        for sign in ["", "-"] {
            let n = Number::parse(&format!("{sign}0.000000000000000000e{e}")).unwrap();
            for (path, result) in [("serialization", number_serialization(&n)), ("encoder", number_encoder(&n))] {
                assert_eq!(result.is_ok(), written, "{path} {sign}e{e}");
                if written {
                    assert_eq!(result.unwrap(), "0", "{path} {sign}e{e}");
                }
            }
        }
    }
}

// Foundation refuses exponent text longer than 4 characters, sign included (measured).
#[test]
fn exponent_text_over_four_characters_is_refused_on_both_paths() {
    for raw in ["1.5e00005", "1.5e+0005", "0e-0005", "0e-1000", "0e10000", "0.000000000000000000e00005", "0e-2147483648"] {
        let n = Number::parse(raw).unwrap();
        assert!(number_serialization(&n).is_err(), "serialization {raw}");
        assert!(number_encoder(&n).is_err(), "encoder {raw}");
    }
    for (raw, written) in [("1.5e0005", "150000"), ("0e-999", "0"), ("0e9999", "0")] {
        let n = Number::parse(raw).unwrap();
        assert_eq!(number_serialization(&n).unwrap(), written, "serialization {raw}");
        assert_eq!(number_encoder(&n).unwrap(), written, "encoder {raw}");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn serialization_orders_keys_by_collation_not_by_byte() {
    let keys = ["B", "b", "a_b", "a b", "A", "a", "a10", "a2", "\u{e9}", "z"];
    let order = collation::sort(&keys).unwrap();
    let sorted: Vec<&str> = order.iter().map(|&i| keys[i]).collect();
    assert_eq!(sorted, ["a", "A", "a b", "a_b", "a2", "a10", "b", "B", "\u{e9}", "z"]);
}

// CF compares these three keys as a loop (measured), so there is no single order. 33 keys
// reach std's merge sort (insertion sort below 21), which may panic on such a comparison;
// `sort` must answer None every time, whatever the input order.
#[cfg(target_os = "macos")]
#[test]
fn keys_without_a_total_order_are_refused_not_panicked_on() {
    let filler: Vec<String> = (0..30).map(|i| format!("k{i:02}")).collect();
    let mut keys: Vec<&str> = vec!["\u{c5}\\\u{3054}", "a4\u{ff5e}0\u{ff35}@=", "a\u{ff35}"];
    keys.extend(filler.iter().map(String::as_str));
    for turn in 0..keys.len() {
        keys.rotate_left(1);
        assert!(collation::sort(&keys).is_none(), "rotation {turn}");
        keys.reverse();
        assert!(collation::sort(&keys).is_none(), "reversed rotation {turn}");
        keys.reverse();
    }
}

// `0.` plus 129 zeros and `e129` has a scale of 0, but Foundation refuses 129 fraction digits; the
// writer used to print it as 0.
#[test]
fn decimals_foundation_does_not_read_are_not_written() {
    let n = Number::parse(&format!("0.{}e129", "0".repeat(129))).unwrap();
    assert!(number_serialization(&n).is_err());
    assert!(number_encoder(&n).is_err());
}
