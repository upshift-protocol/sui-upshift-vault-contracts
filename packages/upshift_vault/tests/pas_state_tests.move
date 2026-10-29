#[test_only]
module upshift_vault::pas_state_tests;

use std::unit_test::assert_eq;
use upshift_vault::pas_state;

#[test]
fun limit_rounds_up() {
    assert_eq!(pas_state::new_allocation(5_000, 0).limit(3), option::some(2));
}

#[test]
fun limit_is_none_at_full_bps() {
    assert_eq!(pas_state::new_allocation(10_000, 0).limit(1_000), option::none());
}

#[test]
fun limit_is_zero_with_a_zero_deposit_cap() {
    assert_eq!(pas_state::new_allocation(5_000, 0).limit(0), option::some(0));
}

#[test]
fun is_listed_needs_bps() {
    assert_eq!(pas_state::new_allocation(0, 5).is_listed(), false);
    assert_eq!(pas_state::new_allocation(1, 0).is_listed(), true);
}

#[test]
fun record_deposit_allows_the_limit_exactly() {
    let mut allocation = pas_state::new_allocation(5_000, 0);
    allocation.record_deposit(500_000, 1_000_000);
    assert_eq!(allocation.deposited(), 500_000);
}

#[test, expected_failure(abort_code = pas_state::EAboveAllocation)]
fun record_deposit_above_limit_aborts() {
    let mut allocation = pas_state::new_allocation(5_000, 500_000);
    allocation.record_deposit(1, 1_000_000);
}

#[test]
fun record_deposit_counts_at_full_bps() {
    let mut allocation = pas_state::new_allocation(10_000, 0);
    allocation.record_deposit(7, 1);
    assert_eq!(allocation.deposited(), 7);
}

#[test]
fun record_withdrawal_stops_at_zero() {
    let mut allocation = pas_state::new_allocation(5_000, 100);
    allocation.record_withdrawal(150);
    assert_eq!(allocation.deposited(), 0);
}

#[test, expected_failure(abort_code = pas_state::EAboveAllocation)]
fun deposit_after_cap_lowered_below_used_aborts() {
    let mut allocation = pas_state::new_allocation(5_000, 400_000);
    allocation.record_deposit(1, 600_000);
}

#[test]
fun withdrawal_below_lowered_limit_reopens_deposits() {
    let mut allocation = pas_state::new_allocation(5_000, 400_000);
    allocation.record_withdrawal(200_000);
    allocation.record_deposit(100_000, 600_000);
    assert_eq!(allocation.deposited(), 300_000);
}

#[test, expected_failure(abort_code = pas_state::EInvalidBps)]
fun bps_above_full_aborts() {
    pas_state::new_allocation(10_001, 0);
}

#[test, expected_failure(abort_code = pas_state::EInvalidBps)]
fun set_bps_above_full_aborts() {
    let mut allocation = pas_state::new_allocation(5_000, 0);
    allocation.set_bps(10_001);
}
