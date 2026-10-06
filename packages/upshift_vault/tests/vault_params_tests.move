#[test_only]
module upshift_vault::vault_params_tests;

use std::unit_test::assert_eq;
use upshift_vault::{fees, vault_params};

#[test]
fun params_return_each_creation_input() {
    // Every argument is distinct so that a swapped field fails an assertion.
    let fee_params = fees::new_params(
        200,
        200_000,
        50,
        2_592_000_000,
        vector[fees::collector(@0xF1, 1_000_000)],
        vector[],
    );
    let params = vault_params::new(
        @0xA,
        vector[@0xB, @0xC],
        1_000,
        11,
        12,
        13,
        14,
        15,
        16,
        true,
        vector[@0xD],
        17,
        18,
        19,
        fee_params,
    );
    assert_eq!(params.owner(), @0xA);
    assert_eq!(*params.operators(), vector[@0xB, @0xC]);
    assert_eq!(params.share_offset(), 1_000);
    assert_eq!(params.min_deposit(), 11);
    assert_eq!(params.deposit_cap(), 12);
    assert_eq!(params.max_deposit_amount(), 13);
    assert_eq!(params.max_withdrawal_amount(), 14);
    assert_eq!(params.aum_increase_limit_bps(), 15);
    assert_eq!(params.aum_decrease_limit_bps(), 16);
    assert!(params.allow_list_enabled());
    assert_eq!(*params.allowed_addresses(), vector[@0xD]);
    assert_eq!(params.cooldown_ms(), 17);
    assert_eq!(params.fulfillment_window_ms(), 18);
    assert_eq!(params.timelock_delay_ms(), 19);
    assert_eq!(*params.fees(), fee_params);
}

#[test]
fun params_are_not_validated_at_construction() {
    // Validation belongs to vault creation; the constructor only carries values.
    let params = vault_params::new(
        @0x0,
        vector[],
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        false,
        vector[],
        0,
        0,
        0,
        fees::new_params(0, 0, 0, 0, vector[], vector[]),
    );
    assert_eq!(params.owner(), @0x0);
    assert_eq!(params.share_offset(), 0);
    assert!(!params.allow_list_enabled());
    assert!(params.operators().is_empty());
}
