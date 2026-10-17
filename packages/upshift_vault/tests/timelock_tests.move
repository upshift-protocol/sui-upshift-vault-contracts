#[test_only]
module upshift_vault::timelock_tests;

use std::{u64, unit_test::assert_eq};
use sui::clock::{Self, Clock};
use upshift_vault::timelock;

use fun timelock::cancel as UID.cancel;
use fun timelock::execute as UID.execute;
use fun timelock::expires_at_ms as UID.expires_at_ms;
use fun timelock::pending_value as UID.pending_value;
use fun timelock::ready_at_ms as UID.ready_at_ms;
use fun timelock::schedule as UID.schedule;

/// How long a change stays executable once it is ready: 14 days.
const EXECUTION_WINDOW_MS: u64 = 1_209_600_000;

public struct RateKey() has copy, drop, store;
public struct OtherKey() has copy, drop, store;

fun setup(now_ms: u64): (UID, Clock) {
    let ctx = &mut tx_context::dummy();
    let mut clock = clock::create_for_testing(ctx);
    clock.set_for_testing(now_ms);
    (object::new(ctx), clock)
}

fun teardown(parent: UID, clock: Clock) {
    parent.delete();
    clock.destroy_for_testing();
}

#[test]
fun scheduled_change_executes_at_its_ready_time() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    assert_eq!(parent.ready_at_ms<_, u64>(RateKey()), option::some(1_500));
    assert_eq!(parent.pending_value<_, u64>(RateKey()), option::some(250));

    clock.set_for_testing(1_500);
    let value: u64 = parent.execute(RateKey(), &clock);
    assert_eq!(value, 250);
    assert_eq!(parent.ready_at_ms<_, u64>(RateKey()), option::none());
    assert_eq!(parent.pending_value<_, u64>(RateKey()), option::none());
    teardown(parent, clock);
}

#[test]
fun scheduling_returns_the_ready_time_and_no_replaced_change() {
    let (mut parent, clock) = setup(1_000);
    let (ready_at_ms, replaced) = parent.schedule(RateKey(), 250u64, 500, &clock);
    assert_eq!(ready_at_ms, 1_500);
    assert_eq!(replaced, option::none());
    teardown(parent, clock);
}

#[test]
fun scheduled_change_executes_one_millisecond_before_it_expires() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    // Ready at 1,500 and executable for 14 days from then.
    assert_eq!(parent.expires_at_ms<_, u64>(RateKey()), option::some(1_500 + EXECUTION_WINDOW_MS));
    clock.set_for_testing(1_500 + EXECUTION_WINDOW_MS - 1);
    let value: u64 = parent.execute(RateKey(), &clock);
    assert_eq!(value, 250);
    assert_eq!(parent.expires_at_ms<_, u64>(RateKey()), option::none());
    teardown(parent, clock);
}

#[test, expected_failure(abort_code = timelock::EExpired, location = timelock)]
fun scheduled_change_cannot_execute_once_it_has_expired() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_500 + EXECUTION_WINDOW_MS);
    let _value: u64 = parent.execute(RateKey(), &clock);
    abort
}

#[test]
fun expired_change_can_be_cancelled() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_500 + EXECUTION_WINDOW_MS);
    let value: u64 = parent.cancel(RateKey());
    assert_eq!(value, 250);
    teardown(parent, clock);
}

#[test]
fun expired_change_can_be_scheduled_again() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_500 + EXECUTION_WINDOW_MS);
    let (ready_at_ms, replaced) = parent.schedule(RateKey(), 300u64, 500, &clock);
    assert_eq!(replaced, option::some(250));
    assert_eq!(ready_at_ms, 2_000 + EXECUTION_WINDOW_MS);
    assert_eq!(
        parent.expires_at_ms<_, u64>(RateKey()),
        option::some(2_000 + 2 * EXECUTION_WINDOW_MS),
    );
    teardown(parent, clock);
}

#[test, expected_failure(abort_code = timelock::EReadyTimeOverflow, location = timelock)]
fun expiry_beyond_u64_aborts() {
    let (mut parent, clock) = setup(1_000);
    // The ready time fits; the 14 days after it do not.
    parent.schedule(RateKey(), 250u64, u64::max_value!() - 1_000 - EXECUTION_WINDOW_MS + 1, &clock);
    abort
}

#[test]
fun change_whose_expiry_is_the_last_millisecond_is_accepted() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, u64::max_value!() - 1_000 - EXECUTION_WINDOW_MS, &clock);
    assert_eq!(parent.expires_at_ms<_, u64>(RateKey()), option::some(u64::max_value!()));
    teardown(parent, clock);
}

#[test]
fun zero_delay_change_executes_immediately() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    let value: u64 = parent.execute(RateKey(), &clock);
    assert_eq!(value, 250);
    teardown(parent, clock);
}

#[test]
fun rescheduling_replaces_the_value_and_restarts_the_delay() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_400);
    let (ready_at_ms, replaced) = parent.schedule(RateKey(), 300u64, 500, &clock);
    assert_eq!(ready_at_ms, 1_900);
    assert_eq!(replaced, option::some(250));
    assert_eq!(parent.ready_at_ms<_, u64>(RateKey()), option::some(1_900));
    assert_eq!(parent.pending_value<_, u64>(RateKey()), option::some(300));

    clock.set_for_testing(1_900);
    let value: u64 = parent.execute(RateKey(), &clock);
    assert_eq!(value, 300);
    teardown(parent, clock);
}

#[test, expected_failure(abort_code = timelock::ENotReady, location = timelock)]
fun rescheduling_delays_a_change_that_was_about_to_be_ready() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_499);
    parent.schedule(RateKey(), 300u64, 500, &clock);
    clock.set_for_testing(1_500);
    parent.execute<_, u64>(RateKey(), &clock);
    abort
}

#[test]
fun the_delay_is_fixed_when_the_change_is_scheduled() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    // A later schedule under another key, with another delay, leaves the first untouched.
    parent.schedule(OtherKey(), 7u64, 10, &clock);
    assert_eq!(parent.ready_at_ms<_, u64>(RateKey()), option::some(1_500));
    assert_eq!(parent.ready_at_ms<_, u64>(OtherKey()), option::some(1_010));

    clock.set_for_testing(1_010);
    let other: u64 = parent.execute(OtherKey(), &clock);
    assert_eq!(other, 7);
    assert_eq!(parent.pending_value<_, u64>(RateKey()), option::some(250));
    teardown(parent, clock);
}

#[test]
fun cancelled_change_is_removed_and_can_be_scheduled_again() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    parent.cancel<_, u64>(RateKey());
    assert_eq!(parent.ready_at_ms<_, u64>(RateKey()), option::none());
    parent.schedule(RateKey(), 300u64, 500, &clock);
    assert_eq!(parent.pending_value<_, u64>(RateKey()), option::some(300));
    teardown(parent, clock);
}

#[test]
fun cancelling_returns_the_scheduled_value() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    assert_eq!(parent.cancel<_, u64>(RateKey()), 250);
    teardown(parent, clock);
}

#[test, expected_failure(abort_code = timelock::ENotReady, location = timelock)]
fun change_cannot_execute_one_millisecond_early() {
    let (mut parent, mut clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_499);
    parent.execute<_, u64>(RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun executing_without_a_scheduled_change_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.execute<_, u64>(RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun change_cannot_execute_twice() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.execute<_, u64>(RateKey(), &clock);
    parent.execute<_, u64>(RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun cancelled_change_cannot_execute() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.cancel<_, u64>(RateKey());
    parent.execute<_, u64>(RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun cancelling_without_a_scheduled_change_aborts() {
    let (mut parent, _clock) = setup(1_000);
    parent.cancel<_, u64>(RateKey());
    abort
}

#[test, expected_failure(abort_code = timelock::EReadyTimeOverflow, location = timelock)]
fun ready_time_beyond_u64_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, u64::max_value!() - 999, &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun rescheduling_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.schedule(RateKey(), true, 0, &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun executing_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.execute<_, bool>(RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun cancelling_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.cancel<_, bool>(RateKey());
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun reading_the_ready_time_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.ready_at_ms<_, bool>(RateKey());
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun reading_the_pending_value_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.pending_value<_, bool>(RateKey());
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun reading_the_expiry_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    parent.schedule(RateKey(), 250u64, 0, &clock);
    parent.expires_at_ms<_, bool>(RateKey());
    abort
}
