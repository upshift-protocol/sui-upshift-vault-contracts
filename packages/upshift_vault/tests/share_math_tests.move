#[test_only]
module upshift_vault::share_math_tests;

use std::{u128, u64, unit_test::assert_eq};
use upshift_vault::share_math;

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
fun deposit_with_no_shares_outstanding_mints_at_par() {
    assert_eq!(share_math::shares_for_deposit(1_000_000, 0, 0), 1_000_000);
    assert_eq!(share_math::shares_for_deposit(1, 0, 0), 1);
    assert_eq!(share_math::shares_for_deposit(u64::max_value!(), 0, 0), u64::max_value!());
    // Assets left with no supply do not change the price of the first shares.
    assert_eq!(share_math::shares_for_deposit(1_000_000, 0, 1_000), 1_000_000);
}

#[test]
fun deposit_mints_pro_rata() {
    // At par.
    assert_eq!(share_math::shares_for_deposit(1_000_000, 1_000_000, 1_000_000), 1_000_000);
    // Above par: one share is worth two units.
    assert_eq!(
        share_math::shares_for_deposit(1_000_000_000_000, 1_000_000_000_000, 2_000_000_000_000),
        500_000_000_000,
    );
    assert_eq!(share_math::shares_for_deposit(1, 1_000_000, 3_000_000), 0);
    // Below par: one share is worth half a unit.
    assert_eq!(share_math::shares_for_deposit(500_000, 1_000_000, 500_000), 1_000_000);
    assert_eq!(share_math::shares_for_deposit(500, 1_000, 500), 1_000);
}

#[test]
fun deposit_rounds_down() {
    // [assets, supply, total assets]
    let cases = vector[vector[7, 1_000_000, 3_000_000], vector[1, 2, 5], vector[17, 11, 13]];
    cases.destroy!(|case| {
        let (assets, supply, total) = (case[0], case[1], case[2] as u128);
        let minted = share_math::shares_for_deposit(assets, supply, total) as u128;
        let numerator = (assets as u128) * (supply as u128);
        assert!(minted * total <= numerator);
        assert!((minted + 1) * total > numerator);
    });
}

#[test]
fun redemption_pays_pro_rata() {
    // At par.
    assert_eq!(share_math::assets_for_redemption(1_000_000, 1_000_000, 1_000_000), 1_000_000);
    // Above par: one share is worth two units.
    assert_eq!(
        share_math::assets_for_redemption(500_000_000_000, 1_000_000_000_000, 2_000_000_000_000),
        1_000_000_000_000,
    );
    assert_eq!(share_math::assets_for_redemption(500_000, 1_000_000, 2_000_000), 1_000_000);
    // Below par: one share is worth half a unit.
    assert_eq!(share_math::assets_for_redemption(500_000, 1_000_000, 500_000), 250_000);
    assert_eq!(share_math::assets_for_redemption(500, 1_000, 500), 250);
    assert_eq!(share_math::assets_for_redemption(500_000, 1_000_000, 1), 0);
}

#[test]
fun redemption_rounds_down() {
    // [shares, supply, total assets]
    let cases = vector[
        vector[7, 3_000_000, 1_000_000],
        vector[1, 5, 2],
        vector[11, 13, 17],
        vector[1, 4, 1_000_000_003],
    ];
    cases.destroy!(|case| {
        let (shares, supply, total) = (case[0], case[1], case[2] as u128);
        let paid = share_math::assets_for_redemption(shares, supply, total) as u128;
        let numerator = (shares as u128) * total;
        assert!(paid * (supply as u128) <= numerator);
        assert!((paid + 1) * (supply as u128) > numerator);
    });
}

#[test]
fun redeeming_the_whole_supply_pays_exactly_total_assets() {
    // [supply, total assets]
    let cases = vector[
        vector[1_000, 500],
        vector[1_000_000, 500_000],
        vector[1_000_000, 999_999],
        vector[2_166_176_445, 1_082_000_000],
        vector[1_000_000, 2_000_000],
        vector[3, 1_000_000_001],
    ];
    cases.destroy!(|case| {
        let (supply, total) = (case[0], case[1]);
        assert_eq!(share_math::assets_for_redemption(supply, supply, total as u128), total);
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
        vector[2, 3, 1_000_000],
    ];
    cases.destroy!(|case| {
        let (supply, total, deposit) = (case[0], case[1], case[2]);
        let minted = share_math::shares_for_deposit(deposit, supply, total as u128);
        let redeemed = share_math::assets_for_redemption(
            minted,
            supply + minted,
            (total + deposit) as u128,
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
        let minted = share_math::shares_for_deposit(deposit, supply, total as u128);
        let new_supply = supply + minted;
        let new_total = (total + deposit) as u128;
        let redeemable = share_math::assets_for_redemption(minted, new_supply, new_total);
        assert!(redeemable + 2 >= deposit);
        let before = share_math::assets_for_redemption(supply, supply, total as u128);
        let after = share_math::assets_for_redemption(supply, new_supply, new_total);
        assert!(after <= before + 2);
    });
}

#[test]
fun share_price_rounded_up_differs_only_when_the_division_is_inexact() {
    assert_eq!(share_math::share_price_rounded_up(0, 0, 6), 1_000_000);
    assert_eq!(share_math::share_price_rounded_up(1_000, 0, 6), 1_000_000);
    assert_eq!(share_math::share_price_rounded_up(2_000_000, 1_000_000, 6), 2_000_000);
    assert_eq!(share_math::share_price_rounded_up(2_000_000, 3_000_000, 6), 666_667);
    // Certora I-05: at 2 decimals a price of 101.99 is 102, not 101.
    assert_eq!(share_math::share_price_rounded_up(10_199, 100, 0), 102);
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun share_price_rounded_up_aborts_with_zero_assets_and_outstanding_shares() {
    share_math::share_price_rounded_up(0, 1, 6);
}

#[test]
fun share_price_is_the_redemption_value_of_one_whole_share() {
    // No shares outstanding: par, whether or not assets remain.
    assert_eq!(share_math::share_price(0, 0, 9), 1_000_000_000);
    assert_eq!(share_math::share_price(0, 0, 6), 1_000_000);
    assert_eq!(share_math::share_price(1_000, 0, 6), 1_000_000);
    // Above par.
    assert_eq!(share_math::share_price(2_000_000_000_000, 1_000_000_000_000, 9), 2_000_000_000);
    // Below par.
    assert_eq!(share_math::share_price(500_000, 1_000_000, 6), 500_000);
    // Rounded down: two thirds of a unit.
    assert_eq!(share_math::share_price(2_000_000, 3_000_000, 6), 666_666);
    // The price agrees with the conversion of 10^decimals shares.
    assert_eq!(
        share_math::share_price(2_000_000, 1_000_000, 6),
        share_math::assets_for_redemption(1_000_000, 1_000_000, 2_000_000) as u128,
    );
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun deposit_into_zero_assets_with_outstanding_shares_aborts() {
    share_math::shares_for_deposit(500_000, 1_000_000, 0);
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun redemption_from_zero_assets_with_outstanding_shares_aborts() {
    share_math::assets_for_redemption(500_000, 1_000_000, 0);
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun share_price_with_zero_assets_and_outstanding_shares_aborts() {
    share_math::share_price(0, 1_000_000, 6);
}

#[test, expected_failure(abort_code = share_math::EOutputOverflow, location = share_math)]
fun deposit_result_above_u64_aborts() {
    share_math::shares_for_deposit(1_000_000, u64::max_value!(), 1);
}

#[test]
fun deposit_of_the_largest_amounts_fits_the_intermediate_product() {
    // Two u64 factors never exceed u128, so only the result can be too large.
    let max = u64::max_value!();
    assert_eq!(share_math::shares_for_deposit(max, max, max as u128), max);
}

#[test, expected_failure(abort_code = share_math::EOutputOverflow, location = share_math)]
fun redemption_result_above_u64_aborts() {
    share_math::assets_for_redemption(2, 1, u64::max_value!() as u128);
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun redemption_product_above_u128_aborts() {
    share_math::assets_for_redemption(u64::max_value!(), 1, u128::max_value!());
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun share_price_product_above_u128_aborts() {
    // 10^18 times these assets is one past the largest u128.
    share_math::share_price(u128::max_value!() / 10u128.pow(18) + 1, 1, 18);
}

#[test]
fun share_price_accepts_18_decimals() {
    assert_eq!(share_math::share_price(0, 0, 18), 10u128.pow(18));
    // The largest u64 balance still prices without overflow.
    assert_eq!(
        share_math::share_price(u64::max_value!() as u128, 1, 18),
        (u64::max_value!() as u128) * 10u128.pow(18),
    );
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun share_price_above_18_decimals_aborts() {
    share_math::share_price(1, 1, 19);
}

// The watermark is stored with share_price_rounded_up, so it keeps share_price's bounds.

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun share_price_rounded_up_product_above_u128_aborts() {
    share_math::share_price_rounded_up(u128::max_value!() / 10u128.pow(18) + 1, 1, 18);
}

#[test, expected_failure(abort_code = share_math::EArithmeticOverflow, location = share_math)]
fun share_price_rounded_up_above_18_decimals_aborts() {
    share_math::share_price_rounded_up(1, 1, 19);
}
