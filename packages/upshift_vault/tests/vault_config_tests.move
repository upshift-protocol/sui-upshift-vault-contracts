#[test_only]
module upshift_vault::vault_config_tests;

use std::unit_test::assert_eq;
use upshift_vault::{fees, vault_config};

#[test]
fun configuration_returns_each_creation_input() {
    // Every argument is distinct so that a swapped field fails an assertion.
    let fee_config = fees::new_config(
        200,
        200_000,
        50,
        2_592_000_000,
        vector[fees::collector(@0xF1, 1_000_000)],
        vector[],
    );
    let config = vault_config::new(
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
        fee_config,
    );
    assert_eq!(config.owner(), @0xA);
    assert_eq!(*config.operators(), vector[@0xB, @0xC]);
    assert_eq!(config.share_offset(), 1_000);
    assert_eq!(config.min_deposit(), 11);
    assert_eq!(config.deposit_cap(), 12);
    assert_eq!(config.max_deposit_amount(), 13);
    assert_eq!(config.max_withdrawal_amount(), 14);
    assert_eq!(config.aum_increase_limit_bps(), 15);
    assert_eq!(config.aum_decrease_limit_bps(), 16);
    assert!(config.allow_list_enabled());
    assert_eq!(*config.allowed_addresses(), vector[@0xD]);
    assert_eq!(config.cooldown_ms(), 17);
    assert_eq!(config.fulfillment_window_ms(), 18);
    assert_eq!(config.timelock_delay_ms(), 19);
    assert_eq!(*config.fees(), fee_config);
}

#[test]
fun configuration_is_not_validated_at_construction() {
    // Validation belongs to vault creation; the constructor only carries values.
    let config = vault_config::new(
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
        fees::new_config(0, 0, 0, 0, vector[], vector[]),
    );
    assert_eq!(config.owner(), @0x0);
    assert_eq!(config.share_offset(), 0);
    assert!(!config.allow_list_enabled());
    assert!(config.operators().is_empty());
}
