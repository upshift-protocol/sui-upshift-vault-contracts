#[test_only]
module upshift_vault::share_math_tests;

use std::{u128, u64, unit_test::assert_eq};
use upshift_vault::share_math;

/// Offset used by the reference vectors; the largest value a vault may choose.
const K: u64 = 1_000_000;

#[test]
fun total_assets_nets_collectable_fees_and_floors_at_zero() {
    assert_eq!(share_math::total_assets(5, 7, 2), 10);
    assert_eq!(share_math::total_assets(5, 7, 12), 0);
    assert_eq!(share_math::total_assets(5, 7, 13), 0);
    assert_eq!(share_math::total_assets(0, 0, 0), 0);
    assert_eq!(
        share_math::total_assets(u64::max_value!(), u64::max_value!(), 0),
        2 * (u64::max_value!() as u128),
    );
}

#[test]
fun first_deposit_mints_one_share_per_asset_unit() {
    assert_eq!(share_math::shares_for_deposit(1_000_000, 0, 0, K), 1_000_000);
    assert_eq!(share_math::shares_for_deposit(1, 0, 0, K), 1);
    assert_eq!(share_math::shares_for_deposit(u64::max_value!(), 0, 0, K), u64::max_value!());
    assert_eq!(share_math::shares_for_deposit(500_000, 0, 0, 1_000), 500_000);
}

#[test]
fun deposit_above_par_uses_the_offset_term() {
    assert_eq!(share_math::shares_for_deposit(1_000_000, 1_000_000, 1_000_000, K), 1_000_000);
    assert_eq!(
        share_math::shares_for_deposit(
            1_000_000_000_000,
            1_000_000_000_000,
            2_000_000_000_000,
            K,
        ),
        500_000_249_999,
    );
    assert_eq!(share_math::shares_for_deposit(1, 1_000_000, 3_000_000, K), 0);
}

#[test]
fun deposit_below_par_mints_pro_rata() {
    assert_eq!(share_math::shares_for_deposit(500_000, 1_000_000, 500_000, K), 1_000_000);
    assert_eq!(share_math::shares_for_deposit(500, 1_000, 500, K), 1_000);
    assert_eq!(
        share_math::shares_for_deposit(500_000_000, 1_000_000_000, 500_000_000, K),
        1_000_000_000,
    );
}

#[test]
fun deposit_with_leftover_assets_and_no_supply_mints_fewer_shares_than_assets() {
    // The last holder left 1,000 units behind; the offset term prices the next deposit.
    assert_eq!(share_math::shares_for_deposit(1_000_000, 0, 1_000, 1_000), 500_000);
}

#[test]
fun deposit_rounds_down() {
    let cases = vector[vector[7, 1_000_000, 3_000_000], vector[1, 2, 5], vector[17, 11, 13]];
    cases.destroy!(|case| {
        let (assets, supply, total) = (case[0], case[1], case[2]);
        let minted = share_math::shares_for_deposit(assets, supply, total as u128, K) as u128;
        let numerator = (assets as u128) * ((supply + K) as u128);
        let denominator = (total + K) as u128;
        assert!(minted * denominator <= numerator);
        assert!((minted + 1) * denominator > numerator);
    });
}

#[test]
fun redemption_above_par_uses_the_offset_term() {
    assert_eq!(share_math::assets_for_redemption(1_000_000, 1_000_000, 1_000_000, K), 1_000_000);
    assert_eq!(
        share_math::assets_for_redemption(
            500_000_000_000,
            1_000_000_000_000,
            2_000_000_000_000,
            K,
        ),
        999_999_500_000,
    );
    assert_eq!(share_math::assets_for_redemption(1, 1, 1_000_000, K), 1);
    assert_eq!(share_math::assets_for_redemption(1, 1, 1_000_000_000_000, K), 1_000_000);
    assert_eq!(share_math::assets_for_redemption(4, 4, 1_000_000_000, K), 4_003);
    assert_eq!(share_math::assets_for_redemption(500_000, 1_000_000, 2_000_000, K), 750_000);
}

#[test]
fun redemption_below_par_pays_pro_rata() {
    assert_eq!(share_math::assets_for_redemption(500_000, 1_000_000, 500_000, K), 250_000);
    assert_eq!(share_math::assets_for_redemption(500, 1_000, 500, K), 250);
    assert_eq!(
        share_math::assets_for_redemption(500_000_000, 1_000_000_000, 500_000_000, K),
        250_000_000,
    );
    assert_eq!(share_math::assets_for_redemption(500_000, 1_000_000, 1, K), 0);
}

#[test]
fun redeeming_the_whole_supply_never_exceeds_total_assets() {
    let cases = vector[
        vector[1_000, 500],
        vector[1_000_000, 500_000],
        vector[1_000_000, 999_999],
        vector[2_166_176_445, 1_082_000_000],
        vector[1_000_000, 2_000_000],
    ];
    cases.destroy!(|case| {
        let (supply, total) = (case[0], case[1]);
        assert!(share_math::assets_for_redemption(supply, supply, total as u128, K) <= total);
    });
}

#[test]
fun deposit_then_redeem_never_returns_more_than_deposited() {
    // [supply, total assets, deposit]
    let cases = vector[
        vector[0, 0, 1],
        vector[0, 0, 1_000_000],
        vector[1_000_000, 1_000_000, 500_000],
        vector[123_456, 789_012, 12_345],
        vector[1, 1_000_000_000, 1_000],
        vector[1_000_000_000, 1, 100],
        vector[u64::max_value!() / 2, u64::max_value!() / 2, 1],
        vector[0, 0, u64::max_value!() / 4],
        vector[1_000_000, 500_000, 500_000],
        vector[2_166_176_445, 1_083_088_222, 500_000_000],
    ];
    cases.destroy!(|case| {
        let (supply, total, deposit) = (case[0], case[1], case[2]);
        let minted = share_math::shares_for_deposit(deposit, supply, total as u128, K);
        let redeemed = share_math::assets_for_redemption(
            minted,
            supply + minted,
            (total + deposit) as u128,
            K,
        );
        assert!(redeemed <= deposit);
    });
}

#[test]
fun deposit_after_a_loss_does_not_move_value_to_existing_holders() {
    // [supply, total assets, deposit]
    let cases = vector[
        vector[1_000_000, 500_000, 500_000],
        vector[1_000, 500, 500],
        vector[1_000_000, 999_999, 100_000],
        vector[2_166_176_445, 1_083_088_222, 500_000_000],
    ];
    cases.destroy!(|case| {
        let (supply, total, deposit) = (case[0], case[1], case[2]);
        let minted = share_math::shares_for_deposit(deposit, supply, total as u128, K);
        let new_supply = supply + minted;
        let new_total = (total + deposit) as u128;
        let redeemable = share_math::assets_for_redemption(minted, new_supply, new_total, K);
        assert!(redeemable + 2 >= deposit);
        let before = share_math::assets_for_redemption(supply, supply, total as u128, K);
        let after = share_math::assets_for_redemption(supply, new_supply, new_total, K);
        assert!(after <= before + 2);
    });
}

#[test]
fun share_price_is_the_redemption_value_of_one_whole_share() {
    // Empty vault: par.
    assert_eq!(share_math::share_price(0, 0, K, 9), 1_000_000_000);
    assert_eq!(share_math::share_price(0, 0, 1_000, 6), 1_000_000);
    // Above par the offset term binds.
    assert_eq!(share_math::share_price(2_000_000_000_000, 1_000_000_000_000, K, 9), 1_999_999_000);
    // Below par the pro-rata term binds.
    assert_eq!(share_math::share_price(500_000, 1_000_000, K, 6), 500_000);
    // Leftover assets with no supply are priced by the offset term alone.
    assert_eq!(share_math::share_price(1_000, 0, 1_000, 6), 2_000_000);
    // The price agrees with the conversion of 10^decimals shares.
    assert_eq!(
        share_math::share_price(2_000_000, 1_000_000, K, 6),
        share_math::assets_for_redemption(1_000_000, 1_000_000, 2_000_000, K) as u128,
    );
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun deposit_into_zero_assets_with_outstanding_shares_aborts() {
    share_math::shares_for_deposit(500_000, 1_000_000, 0, K);
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun redemption_from_zero_assets_with_outstanding_shares_aborts() {
    share_math::assets_for_redemption(500_000, 1_000_000, 0, K);
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun share_price_with_zero_assets_and_outstanding_shares_aborts() {
    share_math::share_price(0, 1_000_000, K, 6);
}

#[test, expected_failure(abort_code = share_math::EOutputOverflow, location = share_math)]
fun deposit_result_above_u64_aborts() {
    share_math::shares_for_deposit(1_000_000, u64::max_value!(), 1, K);
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun deposit_product_above_u128_aborts() {
    share_math::shares_for_deposit(u64::max_value!(), u64::max_value!(), 1, K);
}

#[test, expected_failure(abort_code = share_math::EOutputOverflow, location = share_math)]
fun redemption_result_above_u64_aborts() {
    share_math::assets_for_redemption(1_000_000, 0, u64::max_value!() as u128, K);
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun redemption_product_above_u128_aborts() {
    share_math::assets_for_redemption(u64::max_value!(), 0, u64::max_value!() as u128, K);
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun deposit_total_assets_at_the_u128_limit_aborts() {
    share_math::shares_for_deposit(1, 1, u128::max_value!(), K);
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun redemption_total_assets_at_the_u128_limit_aborts() {
    share_math::assets_for_redemption(1, 1, u128::max_value!(), K);
}

#[test]
fun share_price_accepts_the_largest_power_of_ten_in_u128() {
    assert_eq!(share_math::share_price(0, 0, 1, 38), 10u128.pow(38));
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun share_price_unit_above_u128_aborts() {
    share_math::share_price(1, 1, K, 39);
}

#[test, expected_failure(abort_code = share_math::EZeroShareOffset, location = share_math)]
fun deposit_with_a_zero_offset_aborts() {
    share_math::shares_for_deposit(1, 0, 0, 0);
}

#[test, expected_failure(abort_code = share_math::EZeroShareOffset, location = share_math)]
fun redemption_with_a_zero_offset_aborts() {
    // The offset is required even where the pro-rata term alone would be defined.
    share_math::assets_for_redemption(1, 1, 1, 0);
}

#[test, expected_failure(abort_code = share_math::EZeroShareOffset, location = share_math)]
fun share_price_with_a_zero_offset_aborts() {
    share_math::share_price(0, 0, 0, 6);
}
