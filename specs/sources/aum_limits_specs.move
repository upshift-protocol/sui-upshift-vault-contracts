// SPDX-License-Identifier: BUSL-1.1

/// Proves when an AUM report is accepted, what it counts against the 24-hour window, that
/// capital movements move the window's base without touching the counted sums, and that no
/// bound of the limits ever exceeds 100%.
module upshift_vault_specs::aum_limits_specs;

use upshift_vault::aum_limits::{Self, AumLimits};

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, clone, ensures, requires};

#[mode(spec), ext(spec_only)]
const BPS_DENOMINATOR: u64 = 10_000;
#[mode(spec), ext(spec_only)]
const MAX_BPS: u64 = 10_000;
#[mode(spec), ext(spec_only)]
const WINDOW_MS: u64 = 86_400_000;

/// Whether every bound is at most 10,000 basis points. All limits satisfy this: the spec of
/// `new` proves it of the result, and the spec of each function that changes limits proves
/// that limits that satisfied it still do.
#[mode(spec), ext(spec_only, pure)]
fun are_valid_limits(limits: &AumLimits): bool {
    limits.increase_bps() <= MAX_BPS && limits.decrease_bps() <= MAX_BPS &&
    limits.cumulative_increase_bps() <= MAX_BPS &&
    limits.cumulative_decrease_bps() <= MAX_BPS
}

/// `new` aborts only when a bound exceeds 10,000.
#[mode(spec), ext(spec(prove, target = upshift_vault::aum_limits::new))]
fun new_spec(increase_bps: u64, decrease_bps: u64): AumLimits {
    asserts(increase_bps <= MAX_BPS && decrease_bps <= MAX_BPS);
    let limits = aum_limits::new(increase_bps, decrease_bps);
    ensures(are_valid_limits(&limits));
    limits
}

/// `set_report_limits` aborts only when a bound exceeds 10,000. It stores the two bounds, says
/// whether either changed, and leaves the cumulative bounds and the window as they were.
#[mode(spec), ext(spec(prove, target = upshift_vault::aum_limits::set_report_limits))]
fun set_report_limits_spec(limits: &mut AumLimits, increase_bps: u64, decrease_bps: u64): bool {
    asserts(increase_bps <= MAX_BPS && decrease_bps <= MAX_BPS);
    let old = clone!(limits);
    let changed = limits.set_report_limits(increase_bps, decrease_bps);
    ensures(limits.increase_bps() == increase_bps && limits.decrease_bps() == decrease_bps);
    ensures(changed == (old.increase_bps() != increase_bps || old.decrease_bps() != decrease_bps));
    ensures(limits.cumulative_increase_bps() == old.cumulative_increase_bps());
    ensures(limits.cumulative_decrease_bps() == old.cumulative_decrease_bps());
    ensures(limits.window_open() == old.window_open());
    ensures(limits.window_start_ms() == old.window_start_ms());
    ensures(limits.window_base() == old.window_base());
    ensures(limits.window_increase() == old.window_increase());
    ensures(limits.window_decrease() == old.window_decrease());
    ensures(!are_valid_limits(old) || are_valid_limits(limits));
    changed
}

/// `set_cumulative_limits` aborts only when a bound exceeds 10,000. It stores the two
/// cumulative bounds, leaves the per-report bounds as they were, closes the window and clears
/// its base and both sums.
#[mode(spec), ext(spec(prove, target = upshift_vault::aum_limits::set_cumulative_limits))]
fun set_cumulative_limits_spec(limits: &mut AumLimits, increase_bps: u64, decrease_bps: u64) {
    asserts(increase_bps <= MAX_BPS && decrease_bps <= MAX_BPS);
    let old = clone!(limits);
    limits.set_cumulative_limits(increase_bps, decrease_bps);
    ensures(limits.cumulative_increase_bps() == increase_bps);
    ensures(limits.cumulative_decrease_bps() == decrease_bps);
    ensures(limits.increase_bps() == old.increase_bps());
    ensures(limits.decrease_bps() == old.decrease_bps());
    ensures(!limits.window_open() && limits.window_base() == 0);
    ensures(limits.window_increase() == 0 && limits.window_decrease() == 0);
    ensures(!are_valid_limits(old) || are_valid_limits(limits));
}

/// A report that repeats the value never aborts and changes nothing. Any other report aborts
/// exactly when it starts from zero, exceeds the per-report bound, carries a time before the
/// open window started, or takes the sum of its direction past the cumulative bound of the
/// window. When it succeeds, the window is open from the time it was opened at, that sum
/// grows by the change, the other sum is zero in a new window and untouched otherwise, and
/// the bounds stay as they were.
#[mode(spec), ext(spec(prove, target = upshift_vault::aum_limits::record_report))]
fun record_report_spec(limits: &mut AumLimits, previous: u64, reported: u64, now_ms: u64) {
    // With a bound above 100% the sum of a window could outgrow u64: one more way to abort.
    requires(are_valid_limits(limits));
    let old = clone!(limits);
    let (changed, is_increase) = (reported != previous, reported > previous);
    let (bps, delta) = (BPS_DENOMINATOR.to_int(), reported.to_int().sub(previous.to_int()).abs());
    // The report opens a new window when none is open or 24 hours have passed.
    let opens_window =
        !old.window_open() ||
        now_ms.to_int().sub(old.window_start_ms().to_int()).gte(WINDOW_MS.to_int());
    // A new window starts from `previous` with nothing counted.
    let (base, increase, decrease) = if (opens_window) {
        (previous, 0, 0)
    } else {
        (old.window_base(), old.window_increase(), old.window_decrease())
    };
    let (limit_bps, cumulative_bps, counted, other) = if (is_increase) {
        (old.increase_bps(), old.cumulative_increase_bps(), increase, decrease)
    } else {
        (old.decrease_bps(), old.cumulative_decrease_bps(), decrease, increase)
    };
    let total = counted.to_int().add(delta);
    let budget = cumulative_bps.to_int().mul(base.to_int());
    if (changed) {
        asserts(previous != 0);
        asserts(delta.mul(bps).lte(limit_bps.to_int().mul(previous.to_int())));
        // The age of an open window cannot be taken at a time before it started.
        asserts(!old.window_open() || now_ms >= old.window_start_ms());
        asserts(total.mul(bps).lte(budget));
    };

    limits.record_report(previous, reported, now_ms);

    if (changed) {
        let (new_sum, new_other) = if (is_increase) {
            (limits.window_increase(), limits.window_decrease())
        } else {
            (limits.window_decrease(), limits.window_increase())
        };
        ensures(limits.window_open() && limits.window_base() == base);
        ensures(limits.window_start_ms() == if (opens_window) now_ms else old.window_start_ms());
        ensures(new_sum.to_int() == total);
        ensures(new_sum.to_int().mul(bps).lte(budget));
        ensures(new_other == other);
        ensures(limits.increase_bps() == old.increase_bps());
        ensures(limits.decrease_bps() == old.decrease_bps());
        ensures(limits.cumulative_increase_bps() == old.cumulative_increase_bps());
        ensures(limits.cumulative_decrease_bps() == old.cumulative_decrease_bps());
    } else {
        ensures(limits == old);
    };
    ensures(!are_valid_limits(old) || are_valid_limits(limits));
}

/// `record_deployment` never aborts. With no window open it changes nothing. With a window
/// open the base grows by the amount, saturating at the u64 maximum, and nothing else changes.
#[mode(spec), ext(spec(prove, target = upshift_vault::aum_limits::record_deployment))]
fun record_deployment_spec(limits: &mut AumLimits, amount: u64) {
    let old = clone!(limits);
    limits.record_deployment(amount);
    if (old.window_open()) {
        let grown = old.window_base().to_int().add(amount.to_int());
        let max = std::u64::max_value!().to_int();
        ensures(limits.window_base().to_int() == if (grown.lte(max)) grown else max);
        ensures(limits.window_open() && limits.window_start_ms() == old.window_start_ms());
        ensures(limits.increase_bps() == old.increase_bps());
        ensures(limits.decrease_bps() == old.decrease_bps());
        ensures(limits.cumulative_increase_bps() == old.cumulative_increase_bps());
        ensures(limits.cumulative_decrease_bps() == old.cumulative_decrease_bps());
        ensures(limits.window_increase() == old.window_increase());
        ensures(limits.window_decrease() == old.window_decrease());
    } else {
        ensures(limits == old);
    };
    ensures(!are_valid_limits(old) || are_valid_limits(limits));
}

/// `record_return` never aborts. With no window open it changes nothing. With a window open
/// the base shrinks by the amount, down to zero, and nothing else changes.
#[mode(spec), ext(spec(prove, target = upshift_vault::aum_limits::record_return))]
fun record_return_spec(limits: &mut AumLimits, amount: u64) {
    let old = clone!(limits);
    limits.record_return(amount);
    if (old.window_open()) {
        let (shrunk, zero) = (old.window_base().to_int().sub(amount.to_int()), 0u64.to_int());
        ensures(limits.window_base().to_int() == if (shrunk.gte(zero)) shrunk else zero);
        ensures(limits.window_open() && limits.window_start_ms() == old.window_start_ms());
        ensures(limits.increase_bps() == old.increase_bps());
        ensures(limits.decrease_bps() == old.decrease_bps());
        ensures(limits.cumulative_increase_bps() == old.cumulative_increase_bps());
        ensures(limits.cumulative_decrease_bps() == old.cumulative_decrease_bps());
        ensures(limits.window_increase() == old.window_increase());
        ensures(limits.window_decrease() == old.window_decrease());
    } else {
        ensures(limits == old);
    };
    ensures(!are_valid_limits(old) || are_valid_limits(limits));
}
