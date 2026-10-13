#[test_only]
module upshift_vault::aum_limits_tests;

use std::{u64, unit_test::{assert_eq, destroy}};
use upshift_vault::aum_limits::{Self, AumLimits};

const MS_PER_DAY: u64 = 86_400_000;
const START_MS: u64 = 1_000;
/// Deployed AUM most reports start from.
const BASE: u64 = 1_000_000;

/// Per-report bounds of +10% / -5%, the same as the default cumulative bounds.
fun narrow(): AumLimits {
    aum_limits::new(1_000, 500)
}

/// Per-report bounds of 100%, so only the default cumulative bounds of +10% / -5% bind.
fun wide(): AumLimits {
    aum_limits::new(10_000, 10_000)
}

/// Limits whose increase budget of 100,000 was used up by a window opened at START_MS.
fun exhausted(): AumLimits {
    let mut limits = wide();
    limits.record_report(BASE, 1_100_000, START_MS);
    limits
}

#[test]
fun new_limits_start_with_default_cumulative_bounds_and_no_window() {
    let limits = aum_limits::new(15, 16);
    assert_eq!(limits.increase_bps(), 15);
    assert_eq!(limits.decrease_bps(), 16);
    assert_eq!(limits.cumulative_increase_bps(), 1_000);
    assert_eq!(limits.cumulative_decrease_bps(), 500);
    assert_eq!(limits.window_start_ms(), 0);
    assert_eq!(limits.window_base(), 0);
    assert_eq!(limits.window_increase(), 0);
    assert_eq!(limits.window_decrease(), 0);
    assert!(!limits.window_open());
    destroy(limits);
}

// === Per-report bound ===

#[test]
fun increase_exactly_at_the_report_bound_is_accepted() {
    let mut limits = narrow();
    limits.record_report(BASE, 1_100_000, START_MS);
    destroy(limits);
}

#[test, expected_failure(abort_code = aum_limits::EChangeAboveLimit, location = aum_limits)]
fun increase_one_unit_over_the_report_bound_is_rejected() {
    let mut limits = narrow();
    limits.record_report(BASE, 1_100_001, START_MS);
    abort
}

#[test]
fun decrease_exactly_at_the_report_bound_is_accepted() {
    let mut limits = narrow();
    limits.record_report(BASE, 950_000, START_MS);
    destroy(limits);
}

#[test, expected_failure(abort_code = aum_limits::EChangeAboveLimit, location = aum_limits)]
fun decrease_one_unit_over_the_report_bound_is_rejected() {
    let mut limits = narrow();
    limits.record_report(BASE, 949_999, START_MS);
    abort
}

#[test]
fun report_bound_that_is_not_a_whole_unit_rounds_down() {
    let mut limits = narrow();
    // 10% of 15 is 1.5, so a change of 1 is within the bound.
    limits.record_report(15, 16, START_MS);
    destroy(limits);
}

#[test, expected_failure(abort_code = aum_limits::EChangeAboveLimit, location = aum_limits)]
fun report_bound_that_is_not_a_whole_unit_is_not_rounded_up() {
    let mut limits = narrow();
    limits.record_report(15, 17, START_MS);
    abort
}

#[test, expected_failure(abort_code = aum_limits::EChangeAboveLimit, location = aum_limits)]
fun bound_of_zero_rejects_the_smallest_change() {
    let mut limits = aum_limits::new(0, 10_000);
    limits.record_report(BASE, BASE + 1, START_MS);
    abort
}

#[test, expected_failure(abort_code = aum_limits::EReportFromZero, location = aum_limits)]
fun report_from_zero_to_any_value_is_rejected() {
    let mut limits = wide();
    limits.record_report(0, 1, START_MS);
    abort
}

#[test]
fun report_of_zero_from_zero_is_accepted_and_opens_no_window() {
    let mut limits = narrow();
    limits.record_report(0, 0, START_MS);
    assert!(!limits.window_open());
    assert_eq!(limits.window_base(), 0);
    assert_eq!(limits.window_start_ms(), 0);
    destroy(limits);
}

#[test]
fun unchanged_report_is_accepted_and_opens_no_window() {
    let mut limits = narrow();
    limits.record_report(BASE, BASE, START_MS);
    assert!(!limits.window_open());
    assert_eq!(limits.window_base(), 0);
    assert_eq!(limits.window_start_ms(), 0);
    destroy(limits);
}

// === Cumulative window ===

#[test]
fun first_bounded_report_opens_a_window_at_the_value_it_starts_from() {
    let mut limits = wide();
    limits.record_report(BASE, 1_060_000, START_MS);
    assert!(limits.window_open());
    assert_eq!(limits.window_start_ms(), START_MS);
    assert_eq!(limits.window_base(), BASE);
    assert_eq!(limits.window_increase(), 60_000);
    assert_eq!(limits.window_decrease(), 0);
    destroy(limits);
}

#[test]
fun increases_within_a_window_add_up_to_the_cumulative_bound() {
    let mut limits = wide();
    limits.record_report(BASE, 1_060_000, START_MS);
    // The budget is 10% of the base of 1,000,000, not of the value reported from.
    limits.record_report(1_060_000, 1_100_000, START_MS + 1);
    assert_eq!(limits.window_start_ms(), START_MS);
    assert_eq!(limits.window_base(), BASE);
    assert_eq!(limits.window_increase(), 100_000);
    destroy(limits);
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun increase_one_unit_over_the_cumulative_bound_is_rejected() {
    let mut limits = wide();
    limits.record_report(BASE, 1_060_000, START_MS);
    limits.record_report(1_060_000, 1_100_001, START_MS + 1);
    abort
}

#[test]
fun decreases_within_a_window_add_up_to_the_cumulative_bound() {
    let mut limits = wide();
    limits.record_report(BASE, 970_000, START_MS);
    limits.record_report(970_000, 950_000, START_MS + 1);
    assert_eq!(limits.window_base(), BASE);
    assert_eq!(limits.window_increase(), 0);
    assert_eq!(limits.window_decrease(), 50_000);
    destroy(limits);
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun decrease_one_unit_over_the_cumulative_bound_is_rejected() {
    let mut limits = wide();
    limits.record_report(BASE, 970_000, START_MS);
    limits.record_report(970_000, 949_999, START_MS + 1);
    abort
}

#[test]
fun increases_and_decreases_use_separate_budgets() {
    let mut limits = exhausted();
    limits.record_report(1_100_000, 1_050_000, START_MS + 1);
    assert_eq!(limits.window_increase(), 100_000);
    assert_eq!(limits.window_decrease(), 50_000);
    destroy(limits);
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun decrease_does_not_restore_the_increase_budget() {
    let mut limits = exhausted();
    limits.record_report(1_100_000, 1_050_000, START_MS + 1);
    limits.record_report(1_050_000, 1_050_001, START_MS + 2);
    abort
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun window_stays_open_until_24_hours_have_passed() {
    let mut limits = exhausted();
    limits.record_report(1_100_000, 1_100_001, START_MS + MS_PER_DAY - 1);
    abort
}

#[test]
fun report_24_hours_after_the_window_opened_starts_a_new_one() {
    let mut limits = exhausted();
    limits.record_report(1_100_000, 1_050_000, START_MS + 1);
    limits.record_report(1_050_000, 1_155_000, START_MS + MS_PER_DAY);
    assert_eq!(limits.window_start_ms(), START_MS + MS_PER_DAY);
    assert_eq!(limits.window_base(), 1_050_000);
    assert_eq!(limits.window_increase(), 105_000);
    assert_eq!(limits.window_decrease(), 0);
    destroy(limits);
}

/// Per-report bounds of 100% with a window opened at BASE and 50,000 of its 100,000
/// increase budget counted.
fun half_used(): AumLimits {
    let mut limits = wide();
    limits.record_report(BASE, BASE + 50_000, START_MS);
    limits
}

#[test]
fun deployment_raises_the_base_of_an_open_window() {
    let mut limits = half_used();
    limits.record_deployment(9_000_000);
    assert_eq!(limits.window_base(), 10_000_000);
    // What was counted stays counted: 950,000 more brings the total to 10% of the new base.
    assert_eq!(limits.window_increase(), 50_000);
    limits.record_report(10_050_000, 11_000_000, START_MS + 1);
    assert_eq!(limits.window_increase(), 1_000_000);
    destroy(limits);
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun increase_one_unit_over_the_bound_of_a_raised_base_is_rejected() {
    let mut limits = half_used();
    limits.record_deployment(9_000_000);
    limits.record_report(10_050_000, 11_000_001, START_MS + 1);
    abort
}

#[test]
fun return_lowers_the_base_of_an_open_window() {
    let mut limits = half_used();
    limits.record_return(400_000);
    assert_eq!(limits.window_base(), 600_000);
    assert_eq!(limits.window_increase(), 50_000);
    // 10,000 more brings the total to 10% of the lowered base.
    limits.record_report(650_000, 660_000, START_MS + 1);
    destroy(limits);
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun return_does_not_free_what_the_window_already_counted() {
    let mut limits = half_used();
    limits.record_return(600_000);
    // The base is 400,000 and 50,000 is counted, above its 10% already.
    limits.record_report(450_000, 450_001, START_MS + 1);
    abort
}

#[test]
fun return_of_more_than_the_base_leaves_the_window_open_at_zero() {
    let mut limits = half_used();
    limits.record_return(2_000_000);
    assert_eq!(limits.window_base(), 0);
    assert!(limits.window_open());
    assert_eq!(limits.window_increase(), 50_000);
    // Capital deployed again is counted from zero, in the same window.
    limits.record_deployment(700_000);
    assert_eq!(limits.window_base(), 700_000);
    assert_eq!(limits.window_start_ms(), START_MS);
    destroy(limits);
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun window_with_a_base_of_zero_accepts_no_change() {
    let mut limits = half_used();
    limits.record_return(2_000_000);
    limits.record_report(50_000, 49_999, START_MS + 1);
    abort
}

#[test]
fun window_with_a_base_of_zero_gives_way_to_a_new_one_after_24_hours() {
    let mut limits = half_used();
    limits.record_return(2_000_000);
    limits.record_report(50_000, 55_000, START_MS + MS_PER_DAY);
    assert_eq!(limits.window_base(), 50_000);
    assert_eq!(limits.window_increase(), 5_000);
    destroy(limits);
}

#[test]
fun capital_movement_without_an_open_window_changes_nothing() {
    let mut limits = wide();
    limits.record_deployment(1_000_000);
    limits.record_return(400_000);
    assert!(!limits.window_open());
    assert_eq!(limits.window_base(), 0);
    destroy(limits);
}

#[test]
fun base_stops_at_the_largest_value() {
    let mut limits = half_used();
    limits.record_deployment(u64::max_value!());
    assert_eq!(limits.window_base(), u64::max_value!());
    destroy(limits);
}

// === Settings ===

#[test]
fun setting_cumulative_limits_replaces_them_and_closes_the_window() {
    let mut limits = exhausted();
    limits.set_cumulative_limits(2_000, 1_500);
    assert_eq!(limits.cumulative_increase_bps(), 2_000);
    assert_eq!(limits.cumulative_decrease_bps(), 1_500);
    assert!(!limits.window_open());
    assert_eq!(limits.window_base(), 0);
    assert_eq!(limits.window_increase(), 0);
    assert_eq!(limits.window_decrease(), 0);

    // The next bounded report opens a window at the value it starts from.
    limits.record_report(1_100_000, 1_320_000, START_MS + 1);
    assert!(limits.window_open());
    assert_eq!(limits.window_start_ms(), START_MS + 1);
    assert_eq!(limits.window_base(), 1_100_000);
    assert_eq!(limits.window_increase(), 220_000);
    destroy(limits);
}

#[test]
fun setting_the_same_cumulative_limits_still_closes_the_window() {
    let mut limits = exhausted();
    limits.record_report(1_100_000, 1_050_000, START_MS + 1);
    limits.set_cumulative_limits(1_000, 500);
    assert_eq!(limits.window_base(), 0);
    assert_eq!(limits.window_increase(), 0);
    assert_eq!(limits.window_decrease(), 0);
    destroy(limits);
}

#[test]
fun setting_report_limits_replaces_them_and_keeps_the_window() {
    let mut limits = exhausted();
    assert!(limits.set_report_limits(5_000, 4_000));
    assert_eq!(limits.increase_bps(), 5_000);
    assert_eq!(limits.decrease_bps(), 4_000);
    assert_eq!(limits.cumulative_increase_bps(), 1_000);
    assert_eq!(limits.cumulative_decrease_bps(), 500);
    assert_eq!(limits.window_start_ms(), START_MS);
    assert_eq!(limits.window_base(), BASE);
    assert_eq!(limits.window_increase(), 100_000);
    destroy(limits);
}

#[test]
fun setting_report_limits_tells_whether_a_bound_changed() {
    let mut limits = narrow();
    assert!(!limits.set_report_limits(1_000, 500));
    assert!(limits.set_report_limits(1_001, 500));
    assert!(limits.set_report_limits(1_001, 499));
    assert!(!limits.set_report_limits(1_001, 499));
    destroy(limits);
}

#[test]
fun bounds_of_exactly_100_percent_are_accepted() {
    let mut limits = aum_limits::new(10_000, 10_000);
    limits.set_report_limits(10_000, 10_000);
    limits.set_cumulative_limits(10_000, 10_000);
    destroy(limits);
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun initial_increase_bound_above_100_percent_is_rejected() {
    destroy(aum_limits::new(10_001, 0));
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun initial_decrease_bound_above_100_percent_is_rejected() {
    destroy(aum_limits::new(0, 10_001));
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun report_increase_bound_above_100_percent_is_rejected() {
    let mut limits = narrow();
    limits.set_report_limits(10_001, 0);
    abort
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun report_decrease_bound_above_100_percent_is_rejected() {
    let mut limits = narrow();
    limits.set_report_limits(0, 10_001);
    abort
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun cumulative_increase_bound_above_100_percent_is_rejected() {
    let mut limits = narrow();
    limits.set_cumulative_limits(10_001, 0);
    abort
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun cumulative_decrease_bound_above_100_percent_is_rejected() {
    let mut limits = narrow();
    limits.set_cumulative_limits(0, 10_001);
    abort
}

// === Width ===

#[test]
fun largest_values_do_not_overflow() {
    let mut limits = wide();
    limits.set_cumulative_limits(10_000, 10_000);
    let half = u64::max_value!() / 2;
    // Doubling the largest value that can be doubled.
    limits.record_report(half, half * 2, START_MS);
    assert_eq!(limits.window_increase(), half);
    // A full write-down of the largest value, in a new window.
    limits.record_report(u64::max_value!(), 0, START_MS + MS_PER_DAY);
    assert_eq!(limits.window_base(), u64::max_value!());
    assert_eq!(limits.window_decrease(), u64::max_value!());
    destroy(limits);
}
