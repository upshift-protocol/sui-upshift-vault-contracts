#[test_only]
module upshift_vault::timelock_tests;

use std::{u64, unit_test::assert_eq};
use sui::clock::{Self, Clock};
use upshift_vault::timelock;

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
    timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    assert_eq!(timelock::ready_at_ms<_, u64>(&parent, RateKey()), option::some(1_500));
    assert_eq!(timelock::pending_value<_, u64>(&parent, RateKey()), option::some(250));

    clock.set_for_testing(1_500);
    let value: u64 = timelock::execute(&mut parent, RateKey(), &clock);
    assert_eq!(value, 250);
    assert_eq!(timelock::ready_at_ms<_, u64>(&parent, RateKey()), option::none());
    assert_eq!(timelock::pending_value<_, u64>(&parent, RateKey()), option::none());
    teardown(parent, clock);
}

#[test]
fun scheduling_returns_the_ready_time_and_no_replaced_change() {
    let (mut parent, clock) = setup(1_000);
    let (ready_at_ms, replaced) = timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    assert_eq!(ready_at_ms, 1_500);
    assert_eq!(replaced, option::none());
    teardown(parent, clock);
}

#[test]
fun scheduled_change_never_expires() {
    let (mut parent, mut clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(u64::max_value!());
    let value: u64 = timelock::execute(&mut parent, RateKey(), &clock);
    assert_eq!(value, 250);
    teardown(parent, clock);
}

#[test]
fun zero_delay_change_executes_immediately() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    let value: u64 = timelock::execute(&mut parent, RateKey(), &clock);
    assert_eq!(value, 250);
    teardown(parent, clock);
}

#[test]
fun rescheduling_replaces_the_value_and_restarts_the_delay() {
    let (mut parent, mut clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_400);
    let (ready_at_ms, replaced) = timelock::schedule(&mut parent, RateKey(), 300u64, 500, &clock);
    assert_eq!(ready_at_ms, 1_900);
    assert_eq!(replaced, option::some(250));
    assert_eq!(timelock::ready_at_ms<_, u64>(&parent, RateKey()), option::some(1_900));
    assert_eq!(timelock::pending_value<_, u64>(&parent, RateKey()), option::some(300));

    clock.set_for_testing(1_900);
    let value: u64 = timelock::execute(&mut parent, RateKey(), &clock);
    assert_eq!(value, 300);
    teardown(parent, clock);
}

#[test, expected_failure(abort_code = timelock::ENotReady, location = timelock)]
fun rescheduling_delays_a_change_that_was_about_to_be_ready() {
    let (mut parent, mut clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_499);
    timelock::schedule(&mut parent, RateKey(), 300u64, 500, &clock);
    clock.set_for_testing(1_500);
    timelock::execute<_, u64>(&mut parent, RateKey(), &clock);
    abort
}

#[test]
fun the_delay_is_fixed_when_the_change_is_scheduled() {
    let (mut parent, mut clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    // A later schedule under another key, with another delay, leaves the first untouched.
    timelock::schedule(&mut parent, OtherKey(), 7u64, 10, &clock);
    assert_eq!(timelock::ready_at_ms<_, u64>(&parent, RateKey()), option::some(1_500));
    assert_eq!(timelock::ready_at_ms<_, u64>(&parent, OtherKey()), option::some(1_010));

    clock.set_for_testing(1_010);
    let other: u64 = timelock::execute(&mut parent, OtherKey(), &clock);
    assert_eq!(other, 7);
    assert_eq!(timelock::pending_value<_, u64>(&parent, RateKey()), option::some(250));
    teardown(parent, clock);
}

#[test]
fun cancelled_change_is_removed_and_can_be_scheduled_again() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    timelock::cancel<_, u64>(&mut parent, RateKey());
    assert_eq!(timelock::ready_at_ms<_, u64>(&parent, RateKey()), option::none());
    timelock::schedule(&mut parent, RateKey(), 300u64, 500, &clock);
    assert_eq!(timelock::pending_value<_, u64>(&parent, RateKey()), option::some(300));
    teardown(parent, clock);
}

#[test, expected_failure(abort_code = timelock::ENotReady, location = timelock)]
fun change_cannot_execute_one_millisecond_early() {
    let (mut parent, mut clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 500, &clock);
    clock.set_for_testing(1_499);
    timelock::execute<_, u64>(&mut parent, RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun executing_without_a_scheduled_change_aborts() {
    let (mut parent, clock) = setup(1_000);
    timelock::execute<_, u64>(&mut parent, RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun change_cannot_execute_twice() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    timelock::execute<_, u64>(&mut parent, RateKey(), &clock);
    timelock::execute<_, u64>(&mut parent, RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun cancelled_change_cannot_execute() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    timelock::cancel<_, u64>(&mut parent, RateKey());
    timelock::execute<_, u64>(&mut parent, RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun cancelling_without_a_scheduled_change_aborts() {
    let (mut parent, _clock) = setup(1_000);
    timelock::cancel<_, u64>(&mut parent, RateKey());
    abort
}

#[test, expected_failure(abort_code = timelock::EReadyTimeOverflow, location = timelock)]
fun ready_time_beyond_u64_aborts() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, u64::max_value!() - 999, &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun rescheduling_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    timelock::schedule(&mut parent, RateKey(), true, 0, &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun executing_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    timelock::execute<_, bool>(&mut parent, RateKey(), &clock);
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun cancelling_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    timelock::cancel<_, bool>(&mut parent, RateKey());
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun reading_the_ready_time_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    timelock::ready_at_ms<_, bool>(&parent, RateKey());
    abort
}

#[test, expected_failure(abort_code = timelock::EValueTypeMismatch, location = timelock)]
fun reading_the_pending_value_with_another_value_type_aborts() {
    let (mut parent, clock) = setup(1_000);
    timelock::schedule(&mut parent, RateKey(), 250u64, 0, &clock);
    timelock::pending_value<_, bool>(&parent, RateKey());
    abort
}
