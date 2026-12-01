#[test_only]
module upshift_vault::withdrawal_tests;

use std::{u64, unit_test::assert_eq};
use sui::{balance, clock::{Self, Clock}, derived_object, test_scenario as ts};
use upshift_vault::withdrawal::{Self, WithdrawalRequest};

use fun withdrawal::derive_address as ID.derive_withdrawal_address;

const OWNER: address = @0xA;
const PAYOUT: address = @0xB;
const FINALIZER: address = @0xC;
const MAX_WITHDRAWAL: u64 = 4_000;

public struct TEST_SHARE has drop {}

/// A bare UID stands in for the Vault's UID.
fun setup(now_ms: u64): (UID, Clock) {
    let ctx = &mut tx_context::dummy();
    let mut clock = clock::create_for_testing(ctx);
    clock.set_for_testing(now_ms);
    (object::new(ctx), clock)
}

fun teardown(vault_uid: UID, clock: Clock) {
    vault_uid.delete();
    clock.destroy_for_testing();
}

fun new_request(
    vault_uid: &mut UID,
    owner: address,
    request_id: u64,
    cooldown_ms: u64,
    fulfillment_window_ms: u64,
    clock: &Clock,
): WithdrawalRequest<TEST_SHARE> {
    withdrawal::new(
        vault_uid,
        balance::create_for_testing(500),
        owner,
        request_id,
        PAYOUT,
        option::some(FINALIZER),
        cooldown_ms,
        fulfillment_window_ms,
        MAX_WITHDRAWAL,
        clock,
    )
}

fun destroy_request(request: WithdrawalRequest<TEST_SHARE>): u64 {
    request.destroy().destroy_for_testing()
}

#[test]
fun request_records_its_inputs_and_stamps_timing_at_creation() {
    let (mut vault_uid, mut clock) = setup(1_000);
    let request = new_request(&mut vault_uid, OWNER, 7, 300, 2_000, &clock);
    assert_eq!(request.vault_id(), vault_uid.to_inner());
    assert_eq!(request.owner(), OWNER);
    assert_eq!(request.request_id(), 7);
    assert_eq!(request.shares(), 500);
    assert_eq!(request.payout(), PAYOUT);
    assert_eq!(request.finalizer(), option::some(FINALIZER));
    assert_eq!(request.requested_at_ms(), 1_000);
    assert_eq!(request.eligible_at_ms(), 1_300);
    assert_eq!(request.expires_at_ms(), option::some(3_300));
    assert_eq!(request.max_withdrawal_amount(), MAX_WITHDRAWAL);

    // Later clock movement does not change the stamped timing.
    clock.set_for_testing(9_000);
    assert_eq!(request.eligible_at_ms(), 1_300);
    assert_eq!(request.expires_at_ms(), option::some(3_300));
    assert_eq!(destroy_request(request), 500);
    teardown(vault_uid, clock);
}

#[test]
fun zero_window_never_expires_and_zero_cooldown_is_eligible_at_once() {
    let (mut vault_uid, clock) = setup(1_000);
    let request = withdrawal::new<TEST_SHARE>(
        &mut vault_uid,
        balance::create_for_testing(1),
        OWNER,
        0,
        OWNER,
        option::none(),
        0,
        0,
        1,
        &clock,
    );
    assert_eq!(request.eligible_at_ms(), 1_000);
    assert_eq!(request.expires_at_ms(), option::none());
    assert_eq!(request.finalizer(), option::none());
    assert_eq!(request.payout(), OWNER);
    assert_eq!(destroy_request(request), 1);
    teardown(vault_uid, clock);
}

#[test]
fun request_address_is_derived_from_vault_owner_and_request_id() {
    let (mut vault_uid, clock) = setup(1_000);
    let vault_id = vault_uid.to_inner();
    let first = new_request(&mut vault_uid, OWNER, 7, 0, 0, &clock);
    let second = new_request(&mut vault_uid, OWNER, 8, 0, 0, &clock);
    // Another owner may use the same numeric ID.
    let other = new_request(&mut vault_uid, PAYOUT, 7, 0, 0, &clock);
    assert_eq!(object::id_address(&first), vault_id.derive_withdrawal_address(OWNER, 7));
    assert_eq!(object::id_address(&second), vault_id.derive_withdrawal_address(OWNER, 8));
    assert_eq!(object::id_address(&other), vault_id.derive_withdrawal_address(PAYOUT, 7));
    assert!(object::id(&first) != object::id(&second));
    assert!(object::id(&first) != object::id(&other));

    // The same key under another vault derives another address.
    let other_vault_id = @0xFA11.to_id();
    assert!(
        other_vault_id.derive_withdrawal_address(OWNER, 7)
            != vault_id.derive_withdrawal_address(OWNER, 7),
    );
    destroy_request(first);
    destroy_request(second);
    destroy_request(other);
    teardown(vault_uid, clock);
}

#[test]
fun shared_request_can_be_taken_and_destroyed_by_another_sender() {
    let mut scenario = ts::begin(OWNER);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);
    let mut vault_uid = object::new(scenario.ctx());
    let request = new_request(&mut vault_uid, OWNER, 7, 300, 0, &clock);
    let request_id = object::id(&request);
    request.share();

    scenario.next_tx(FINALIZER);
    let request = scenario.take_shared_by_id<WithdrawalRequest<TEST_SHARE>>(request_id);
    assert_eq!(request.owner(), OWNER);
    assert_eq!(request.shares(), 500);
    assert_eq!(destroy_request(request), 500);

    teardown(vault_uid, clock);
    scenario.end();
}

#[
    test,
    expected_failure(
        abort_code = derived_object::EObjectAlreadyExists,
        location = derived_object,
    ),
]
fun live_request_key_cannot_be_claimed_again() {
    let (mut vault_uid, clock) = setup(1_000);
    let _first = new_request(&mut vault_uid, OWNER, 7, 0, 0, &clock);
    let _second = new_request(&mut vault_uid, OWNER, 7, 0, 0, &clock);
    abort
}

#[
    test,
    expected_failure(
        abort_code = derived_object::EObjectAlreadyExists,
        location = derived_object,
    ),
]
fun destroyed_request_key_cannot_be_claimed_again() {
    let (mut vault_uid, clock) = setup(1_000);
    destroy_request(new_request(&mut vault_uid, OWNER, 7, 0, 0, &clock));
    let _again = new_request(&mut vault_uid, OWNER, 7, 0, 0, &clock);
    abort
}

#[test, expected_failure(abort_code = withdrawal::ETimingOverflow, location = withdrawal)]
fun eligibility_beyond_u64_aborts() {
    let (mut vault_uid, clock) = setup(1_000);
    let _request = new_request(&mut vault_uid, OWNER, 7, u64::max_value!() - 999, 0, &clock);
    abort
}

#[test, expected_failure(abort_code = withdrawal::ETimingOverflow, location = withdrawal)]
fun expiry_beyond_u64_aborts() {
    let (mut vault_uid, clock) = setup(1_000);
    let _request = new_request(&mut vault_uid, OWNER, 7, 300, u64::max_value!() - 1_299, &clock);
    abort
}

#[test]
fun timing_at_the_u64_limit_is_accepted() {
    let (mut vault_uid, clock) = setup(1_000);
    let request = new_request(&mut vault_uid, OWNER, 7, 300, u64::max_value!() - 1_300, &clock);
    assert_eq!(request.expires_at_ms(), option::some(u64::max_value!()));
    destroy_request(request);
    teardown(vault_uid, clock);
}

#[test]
fun expedition_moves_eligibility_to_now_and_returns_the_previous_time() {
    let (mut vault_uid, clock) = setup(1_000);
    let mut request = new_request(&mut vault_uid, OWNER, 1, 300, 2_000, &clock);
    assert_eq!(request.expedite(1_100), option::some(1_300));
    assert_eq!(request.eligible_at_ms(), 1_100);
    // Expiry and the request time are as stamped at creation.
    assert_eq!(request.expires_at_ms(), option::some(3_300));
    assert_eq!(request.requested_at_ms(), 1_000);
    destroy_request(request);
    teardown(vault_uid, clock);
}

#[test]
fun expedition_at_or_after_eligibility_changes_nothing() {
    let (mut vault_uid, clock) = setup(1_000);
    let mut request = new_request(&mut vault_uid, OWNER, 1, 300, 2_000, &clock);
    assert_eq!(request.expedite(1_300), option::none());
    assert_eq!(request.expedite(5_000), option::none());
    assert_eq!(request.eligible_at_ms(), 1_300);
    destroy_request(request);
    teardown(vault_uid, clock);
}

#[test]
fun repeated_expedition_only_moves_eligibility_earlier() {
    let (mut vault_uid, clock) = setup(1_000);
    let mut request = new_request(&mut vault_uid, OWNER, 1, 300, 2_000, &clock);
    assert_eq!(request.expedite(1_200), option::some(1_300));
    assert_eq!(request.expedite(1_250), option::none());
    assert_eq!(request.eligible_at_ms(), 1_200);
    assert_eq!(request.expedite(1_100), option::some(1_200));
    assert_eq!(request.eligible_at_ms(), 1_100);
    destroy_request(request);
    teardown(vault_uid, clock);
}
