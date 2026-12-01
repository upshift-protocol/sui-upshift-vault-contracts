// SPDX-License-Identifier: BUSL-1.1

/// Bounds how far an Operator report may move deployed AUM.
/// Applies a per-report bound and a cumulative bound over a fixed 24-hour window.
///
/// Each direction has its own bounds in basis points (10,000 = 100%):
///   per report:  |reported - previous| <= limit * previous
///   per window:  sum of the changes in that direction <= cumulative limit * base
/// `base` is the deployed AUM the first bounded report of the window started from, plus the
/// capital deployed and minus the capital returned since. Capital movements are not reports:
/// they move the base and leave the sums alone.
/// Increases and decreases accumulate separately and never offset each other.
/// A change exactly at a bound is accepted.
///
/// A bounded report opens a new window when none is open or 24 hours have passed
/// since the current one opened. Setting the cumulative limits closes the window.
/// A report that repeats the current value leaves the window untouched. No value can be
/// reported from zero: a percentage of nothing is undefined, so capital is deployed first.
///
/// Callers authorize every operation and apply the pause rule; this module only
/// checks and records the amounts.
module upshift_vault::aum_limits;

const BPS_DENOMINATOR: u128 = 10_000;
const MAX_BPS: u64 = 10_000;
const WINDOW_MS: u64 = 86_400_000; // 24 hours
const DEFAULT_CUMULATIVE_INCREASE_BPS: u64 = 1_000;
const DEFAULT_CUMULATIVE_DECREASE_BPS: u64 = 500;

#[error(code = 0)]
const ELimitAboveFull: vector<u8> = b"AUM bounds must not exceed 10,000 basis points";
#[error(code = 1)]
const EChangeAboveLimit: vector<u8> = b"AUM report exceeds the per-report bound";
#[error(code = 2)]
const ECumulativeChangeAboveLimit: vector<u8> =
    b"AUM reports exceed the cumulative bound of the current window";
#[error(code = 3)]
const EReportFromZero: vector<u8> =
    b"Deployed AUM is zero; deploy capital before reporting a value";

/// Vault-owned bounds and window state; all bounds use basis points.
public struct AumLimits has store {
    increase_bps: u64,
    decrease_bps: u64,
    cumulative_increase_bps: u64,
    cumulative_decrease_bps: u64,
    /// A window stays open when returns bring its base to zero, so that returning capital and
    /// deploying it again cannot clear what the window has counted.
    window_open: bool,
    window_start_ms: u64,
    /// Deployed AUM the window opened at, moved by the capital deployed and returned since.
    window_base: u64,
    /// Sum of the increases reported in the window.
    window_increase: u64,
    /// Sum of the decreases reported in the window.
    window_decrease: u64,
}

/// Start with the given per-report bounds, cumulative bounds of +10% / -5% and no window.
public(package) fun new(increase_bps: u64, decrease_bps: u64): AumLimits {
    assert_bps(increase_bps, decrease_bps);
    AumLimits {
        increase_bps,
        decrease_bps,
        cumulative_increase_bps: DEFAULT_CUMULATIVE_INCREASE_BPS,
        cumulative_decrease_bps: DEFAULT_CUMULATIVE_DECREASE_BPS,
        window_open: false,
        window_start_ms: 0,
        window_base: 0,
        window_increase: 0,
        window_decrease: 0,
    }
}

/// Replace the per-report bounds without touching the window.
/// Returns whether either bound changed.
public(package) fun set_report_limits(
    limits: &mut AumLimits,
    increase_bps: u64,
    decrease_bps: u64,
): bool {
    assert_bps(increase_bps, decrease_bps);
    let changed = limits.increase_bps != increase_bps || limits.decrease_bps != decrease_bps;
    limits.increase_bps = increase_bps;
    limits.decrease_bps = decrease_bps;
    changed
}

/// Replace the cumulative bounds and close the window, even when the bounds are unchanged.
/// The next bounded report opens a new window at the value it starts from.
public(package) fun set_cumulative_limits(
    limits: &mut AumLimits,
    increase_bps: u64,
    decrease_bps: u64,
) {
    assert_bps(increase_bps, decrease_bps);
    limits.cumulative_increase_bps = increase_bps;
    limits.cumulative_decrease_bps = decrease_bps;
    limits.window_open = false;
    limits.window_base = 0;
    limits.window_increase = 0;
    limits.window_decrease = 0;
}

/// Check a report that moves deployed AUM from `previous` to `reported`, and count it
/// against the window. Aborts above the per-report or the cumulative bound, and for any
/// value reported from zero.
public(package) fun record_report(
    limits: &mut AumLimits,
    previous: u64,
    reported: u64,
    now_ms: u64,
) {
    // An unchanged value moves nothing.
    if (reported == previous) return;
    assert!(previous != 0, EReportFromZero);
    let is_increase = reported > previous;
    let delta = reported.diff(previous);
    let limit_bps = if (is_increase) limits.increase_bps else limits.decrease_bps;
    assert!(is_within(delta as u128, limit_bps, previous), EChangeAboveLimit);

    if (!limits.window_open || now_ms - limits.window_start_ms >= WINDOW_MS) {
        limits.window_open = true;
        limits.window_start_ms = now_ms;
        limits.window_base = previous;
        limits.window_increase = 0;
        limits.window_decrease = 0;
    };
    let (counted, cumulative_bps) = if (is_increase) {
        (limits.window_increase, limits.cumulative_increase_bps)
    } else {
        (limits.window_decrease, limits.cumulative_decrease_bps)
    };
    let total = (counted as u128) + (delta as u128);
    assert!(is_within(total, cumulative_bps, limits.window_base), ECumulativeChangeAboveLimit);
    // The bound is at most 100% of the base, so the total fits in u64.
    if (is_increase) {
        limits.window_increase = total as u64;
    } else {
        limits.window_decrease = total as u64;
    };
}

/// Count capital the Operator deployed: the base of an open window grows by the same amount.
public(package) fun record_deployment(limits: &mut AumLimits, amount: u64) {
    if (!limits.window_open) return;
    let room = std::u64::max_value!() - limits.window_base;
    limits.window_base = limits.window_base + amount.min(room);
}

/// Count capital the Operator returned: the base of an open window shrinks by the same
/// amount, down to zero.
public(package) fun record_return(limits: &mut AumLimits, amount: u64) {
    if (!limits.window_open) return;
    limits.window_base = limits.window_base - amount.min(limits.window_base);
}

/// Return the per-report bound on an increase, in basis points.
public fun increase_bps(limits: &AumLimits): u64 {
    limits.increase_bps
}

/// Return the per-report bound on a decrease, in basis points.
public fun decrease_bps(limits: &AumLimits): u64 {
    limits.decrease_bps
}

/// Return the bound on the sum of increases in a 24-hour window, in basis points.
public fun cumulative_increase_bps(limits: &AumLimits): u64 {
    limits.cumulative_increase_bps
}

/// Return the bound on the sum of decreases in a 24-hour window, in basis points.
public fun cumulative_decrease_bps(limits: &AumLimits): u64 {
    limits.cumulative_decrease_bps
}

/// Return whether a 24-hour window is open; it may have run past 24 hours until the next report.
public fun window_open(limits: &AumLimits): bool {
    limits.window_open
}

/// Return when the current window opened; meaningful only while a window is open.
public fun window_start_ms(limits: &AumLimits): u64 {
    limits.window_start_ms
}

/// Return the base of the current window, or zero while no window is open.
public fun window_base(limits: &AumLimits): u64 {
    limits.window_base
}

/// Return the sum of the increases reported in the current window, in asset base units.
public fun window_increase(limits: &AumLimits): u64 {
    limits.window_increase
}

/// Return the sum of the decreases reported in the current window, in asset base units.
public fun window_decrease(limits: &AumLimits): u64 {
    limits.window_decrease
}

fun assert_bps(increase_bps: u64, decrease_bps: u64) {
    assert!(increase_bps <= MAX_BPS && decrease_bps <= MAX_BPS, ELimitAboveFull);
}

/// Compare in multiplied form so that no division rounds the bound.
fun is_within(change: u128, limit_bps: u64, base: u64): bool {
    change * BPS_DENOMINATOR <= (limit_bps as u128) * (base as u128)
}
