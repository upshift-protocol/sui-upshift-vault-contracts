#[test_only]
module upshift_vault::fees_tests;

use std::{u128, u64, unit_test::{assert_eq, destroy}};
use upshift_vault::fees::{Self, Collector, FeeState};

const MS_PER_YEAR: u64 = 31_536_000_000;
const MS_PER_DAY: u64 = 86_400_000;
/// Par price for a 6-decimal share.
const PAR: u128 = 1_000_000;

fun two_collectors(): vector<Collector> {
    vector[fees::collector(@0xA, 333_333), fees::collector(@0xB, 666_667)]
}

/// 2% management, 20% performance, 0.5% instant, 30-day window, created at t = 1,000.
fun new_state(): FeeState {
    let params = fees::new_params(
        200,
        200_000,
        50,
        30 * MS_PER_DAY,
        two_collectors(),
        vector[fees::collector(@0xC, 1_000_000)],
    );
    fees::new_state(params, PAR, 1_000)
}

// === Collectors and creation params ===

#[test]
fun collector_records_address_and_percentage() {
    let collector = fees::collector(@0xA, 250_000);
    assert_eq!(collector.addr(), @0xA);
    assert_eq!(collector.pct(), 250_000);
    assert_eq!(fees::collector(@0xA, 1).pct(), 1);
    assert_eq!(fees::collector(@0xA, 1_000_000).pct(), 1_000_000);
}

#[test, expected_failure(abort_code = fees::EZeroAddress, location = fees)]
fun collector_rejects_the_zero_address() {
    fees::collector(@0x0, 1_000_000);
}

#[test, expected_failure(abort_code = fees::EInvalidPercentage, location = fees)]
fun collector_rejects_a_zero_percentage() {
    fees::collector(@0xA, 0);
}

#[test, expected_failure(abort_code = fees::EInvalidPercentage, location = fees)]
fun collector_rejects_a_percentage_above_the_whole() {
    fees::collector(@0xA, 1_000_001);
}

#[test]
fun collector_lists_totalling_the_whole_are_valid() {
    fees::validate_collectors(&two_collectors());
    fees::validate_collectors(&vector[fees::collector(@0xA, 1_000_000)]);
    // The same address may appear more than once.
    fees::validate_collectors(
        &vector[fees::collector(@0xA, 500_000), fees::collector(@0xA, 500_000)],
    );
}

#[test, expected_failure(abort_code = fees::ENoCollectors, location = fees)]
fun empty_collector_list_is_not_a_valid_replacement() {
    fees::validate_collectors(&vector[]);
}

#[test, expected_failure(abort_code = fees::EInvalidPercentageTotal, location = fees)]
fun collector_list_below_the_whole_is_rejected() {
    fees::validate_collectors(
        &vector[fees::collector(@0xA, 333_333), fees::collector(@0xB, 666_666)],
    );
}

#[test, expected_failure(abort_code = fees::EInvalidPercentageTotal, location = fees)]
fun collector_list_above_the_whole_is_rejected() {
    fees::validate_collectors(
        &vector[fees::collector(@0xA, 333_334), fees::collector(@0xB, 666_667)],
    );
}

#[test]
fun contains_address_finds_only_listed_recipients() {
    let collectors = two_collectors();
    assert!(fees::contains_address(&collectors, @0xA));
    assert!(fees::contains_address(&collectors, @0xB));
    assert!(!fees::contains_address(&collectors, @0xC));
    assert!(!fees::contains_address(&vector[], @0xA));
}

#[test]
fun state_starts_from_the_params_at_the_creation_time() {
    let state = new_state();
    assert_eq!(state.management_fee_bps(), 200);
    assert_eq!(state.performance_fee_rate(), 200_000);
    assert_eq!(state.instant_redemption_fee_bps(), 50);
    assert_eq!(state.watermark_window_ms(), 30 * MS_PER_DAY);
    assert_eq!(state.fees_timestamp_ms(), 1_000);
    assert_eq!(state.watermark_updated_ms(), 1_000);
    assert_eq!(state.high_watermark(), PAR);
    assert_eq!(*state.fee_collectors(), two_collectors());
    assert_eq!(*state.performance_fee_recipients(), vector[fees::collector(@0xC, 1_000_000)]);
    destroy(state);
}

#[test]
fun params_accept_empty_lists_while_the_performance_rate_is_zero() {
    let params = fees::new_params(10_000, 0, 10_000, 0, vector[], vector[]);
    let state = fees::new_state(params, PAR, 0);
    assert!(state.fee_collectors().is_empty());
    assert!(state.performance_fee_recipients().is_empty());
    assert_eq!(state.management_fee_bps(), 10_000);
    assert_eq!(state.performance_fee_rate(), 0);
    assert_eq!(state.instant_redemption_fee_bps(), 10_000);
    destroy(state);
}

#[test]
fun params_accept_the_full_performance_rate_with_a_recipient() {
    let recipients = vector[fees::collector(@0xA, 1_000_000)];
    let params = fees::new_params(0, 1_000_000, 0, 0, vector[], recipients);
    let state = fees::new_state(params, PAR, 0);
    assert_eq!(state.performance_fee_rate(), 1_000_000);
    destroy(state);
}

#[test, expected_failure(abort_code = fees::ENoPerformanceFeeRecipients, location = fees)]
fun params_reject_a_performance_rate_with_no_recipient() {
    // The smallest rate above zero already needs someone to pay.
    fees::new_params(0, 1, 0, 0, vector[], vector[]);
}

#[test, expected_failure(abort_code = fees::ENoPerformanceFeeRecipients, location = fees)]
fun performance_rate_cannot_be_raised_from_zero_with_no_recipient() {
    let mut state = fees::new_state(fees::new_params(0, 0, 0, 0, vector[], vector[]), PAR, 0);
    state.set_performance_fee_rate(1);
    abort
}

#[test]
fun performance_rate_of_zero_is_set_with_no_recipient() {
    let mut state = fees::new_state(fees::new_params(0, 0, 0, 0, vector[], vector[]), PAR, 0);
    assert!(!state.set_performance_fee_rate(0));
    destroy(state);
}

#[test, expected_failure(abort_code = fees::EInvalidPercentageTotal, location = fees)]
fun params_reject_a_nonempty_list_below_the_whole() {
    fees::new_params(0, 0, 0, 0, vector[fees::collector(@0xA, 999_999)], vector[]);
}

#[test, expected_failure(abort_code = fees::EInvalidPercentageTotal, location = fees)]
fun params_reject_a_nonempty_recipient_list_below_the_whole() {
    fees::new_params(0, 0, 0, 0, vector[], vector[fees::collector(@0xA, 999_999)]);
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun params_reject_a_management_rate_above_full() {
    fees::new_params(10_001, 0, 0, 0, vector[], vector[]);
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun params_reject_a_performance_rate_above_full() {
    fees::new_params(0, 1_000_001, 0, 0, vector[], vector[]);
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun params_reject_an_instant_rate_above_full() {
    fees::new_params(0, 0, 10_001, 0, vector[], vector[]);
}

#[test]
fun management_rate_validator_accepts_rates_up_to_full() {
    fees::assert_management_fee_bps(0);
    fees::assert_management_fee_bps(10_000);
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun management_rate_validator_rejects_a_rate_above_full() {
    fees::assert_management_fee_bps(10_001);
}

#[test]
fun params_accept_a_one_year_watermark_window() {
    let params = fees::new_params(0, 0, 0, MS_PER_YEAR, vector[], vector[]);
    let state = fees::new_state(params, PAR, 0);
    assert_eq!(state.watermark_window_ms(), MS_PER_YEAR);
    destroy(state);
}

#[test, expected_failure(abort_code = fees::EWatermarkWindowTooLong, location = fees)]
fun params_reject_a_watermark_window_above_one_year() {
    fees::new_params(0, 0, 0, MS_PER_YEAR + 1, vector[], vector[]);
}

// === Calculations ===

#[test]
fun management_fee_is_annualized_and_rounds_down() {
    let assets = 1_000_000_000_000;
    assert_eq!(fees::management_fee(assets, 200, MS_PER_YEAR), 20_000_000_000);
    assert_eq!(fees::management_fee(assets, 200, MS_PER_YEAR / 2), 10_000_000_000);
    // 1e12 * 200 * 86,400,000 / 3.1536e14 = 54,794,520.54...
    assert_eq!(fees::management_fee(assets, 200, MS_PER_DAY), 54_794_520);
    // Less than one base unit accrues in a millisecond.
    assert_eq!(fees::management_fee(assets, 200, 1), 0);
    assert_eq!(fees::management_fee(assets, 0, MS_PER_YEAR), 0);
    assert_eq!(fees::management_fee(0, 200, MS_PER_YEAR), 0);
    assert_eq!(fees::management_fee(assets, 200, 0), 0);
}

#[test, expected_failure(abort_code = fees::EFeeOverflow, location = fees)]
fun management_fee_above_u64_aborts() {
    fees::management_fee(u64::max_value!() as u128, 10_000, 2 * MS_PER_YEAR);
}

#[test, expected_failure(abort_code = fees::EFeeOverflow, location = fees)]
fun management_fee_product_above_u128_aborts() {
    fees::management_fee(u64::max_value!() as u128, u64::max_value!(), u64::max_value!());
}

#[test]
fun performance_fee_charges_the_gain_above_the_watermark() {
    // Watermark value of the supply: 1.0 * 1,000,000 shares = 1,000,000 assets.
    assert_eq!(fees::performance_fee(1_200_000, 1_000_000, PAR, 6, 200_000), 40_000);
    assert_eq!(fees::performance_fee(1_200_000, 1_000_000, PAR, 6, 1_000_000), 200_000);
    assert_eq!(fees::performance_fee(1_200_000, 1_000_000, PAR, 6, 0), 0);
    // A watermark of 1.5 leaves a gain of 50,000 on 1,550,000 assets.
    assert_eq!(fees::performance_fee(1_550_000, 1_000_000, 1_500_000, 6, 200_000), 10_000);
    // The fee rounds down: 3 * 20% = 0.6.
    assert_eq!(fees::performance_fee(1_000_003, 1_000_000, PAR, 6, 200_000), 0);
}

#[test]
fun performance_fee_is_zero_without_a_gain() {
    assert_eq!(fees::performance_fee(1_000_000, 1_000_000, PAR, 6, 200_000), 0);
    assert_eq!(fees::performance_fee(900_000, 1_000_000, PAR, 6, 200_000), 0);
    assert_eq!(fees::performance_fee(0, 0, PAR, 6, 200_000), 0);
}

#[test]
fun performance_fee_rounds_the_watermark_value_of_the_supply_down() {
    // 1.000001 * 1,500,000 shares = 1,500,001.5 assets, counted as 1,500,001.
    // At a rate of 100% the fee is the gain itself: 1, not 0.
    assert_eq!(fees::performance_fee(1_500_002, 1_500_000, 1_000_001, 6, 1_000_000), 1);
    assert_eq!(fees::performance_fee(1_500_001, 1_500_000, 1_000_001, 6, 1_000_000), 0);
}

/// State with a 20% performance fee, the given recipients and a watermark at par set at time 0.
fun performance_state(recipients: vector<Collector>): FeeState {
    fees::new_state(fees::new_params(0, 200_000, 0, MS_PER_YEAR, vector[], recipients), PAR, 0)
}

fun thirds(): vector<Collector> {
    vector[fees::collector(@0xA, 333_333), fees::collector(@0xB, 666_667)]
}

#[test]
fun fee_due_is_split_between_the_recipients() {
    let state = performance_state(thirds());
    // 20% of the gain of 60,000 is 12,000: 3,999 and 8,000, with one unit left over.
    assert_eq!(state.performance_fee_due(1_060_000, 1_000_000, 6), vector[3_999, 8_000]);
    destroy(state);
}

#[test]
fun nothing_is_due_without_shares_a_gain_or_a_payable_fee() {
    let state = performance_state(thirds());
    assert_eq!(state.performance_fee_due(1_060_000, 0, 6), vector[]);
    assert_eq!(state.performance_fee_due(1_000_000, 1_000_000, 6), vector[]);
    assert_eq!(state.performance_fee_due(900_000, 1_000_000, 6), vector[]);
    // A gain of 4 owes 0.8, which rounds to nothing.
    assert_eq!(state.performance_fee_due(1_000_004, 1_000_000, 6), vector[]);
    // A gain of 10 owes 2, of which one third rounds to nothing.
    assert_eq!(state.performance_fee_due(1_000_010, 1_000_000, 6), vector[]);
    // A gain of 15 owes 3: 0.99 for the first recipient is still nothing.
    assert_eq!(state.performance_fee_due(1_000_015, 1_000_000, 6), vector[]);
    // A gain of 20 owes 4: 1 and 2.
    assert_eq!(state.performance_fee_due(1_000_020, 1_000_000, 6), vector[1, 2]);
    destroy(state);
}

#[test]
fun settlement_moves_the_watermark_and_its_time_whatever_the_window() {
    let mut state = performance_state(thirds());
    // The window is a year; the settlement comes after one millisecond.
    assert_eq!(state.settle_performance_fee(1_060_000, 1_000_000, 6, 1), vector[3_999, 8_000]);
    assert_eq!(state.high_watermark(), 1_060_000);
    assert_eq!(state.watermark_updated_ms(), 1);
    // Nothing more is owed at the same price.
    assert_eq!(state.settle_performance_fee(1_060_000, 1_000_000, 6, 2), vector[]);
    assert_eq!(state.watermark_updated_ms(), 1);
    destroy(state);
}

#[test]
fun settlement_of_nothing_leaves_the_watermark_and_its_time() {
    let mut state = performance_state(thirds());
    assert_eq!(state.settle_performance_fee(1_000_010, 1_000_000, 6, 5), vector[]);
    assert_eq!(state.high_watermark(), PAR);
    assert_eq!(state.watermark_updated_ms(), 0);
    destroy(state);
}

#[test, expected_failure(abort_code = fees::EFeeOverflow, location = fees)]
fun performance_fee_watermark_value_above_u128_aborts() {
    fees::performance_fee(1, u64::max_value!(), u128::max_value!(), 6, 1);
}

#[test]
fun instant_redemption_fee_rounds_up() {
    assert_eq!(fees::instant_redemption_fee(1_000_000, 50), 5_000);
    assert_eq!(fees::instant_redemption_fee(1, 1), 1);
    assert_eq!(fees::instant_redemption_fee(10_001, 1), 2);
    assert_eq!(fees::instant_redemption_fee(10_000, 1), 1);
    assert_eq!(fees::instant_redemption_fee(0, 50), 0);
    assert_eq!(fees::instant_redemption_fee(1_000_000, 0), 0);
    // At 100% the fee is the whole gross amount, never more.
    assert_eq!(fees::instant_redemption_fee(u64::max_value!(), 10_000), u64::max_value!());
}

#[test, expected_failure(abort_code = fees::EFeeOverflow, location = fees)]
fun instant_redemption_fee_above_u64_aborts() {
    fees::instant_redemption_fee(u64::max_value!(), 10_001);
}

#[test]
fun split_rounds_each_payout_down_and_leaves_dust() {
    assert_eq!(fees::split_fee(100, &two_collectors()), vector[33, 66]);
    assert_eq!(fees::split_fee(3_000_000, &two_collectors()), vector[999_999, 2_000_001]);
    assert_eq!(fees::split_fee(0, &two_collectors()), vector[0, 0]);
    assert_eq!(fees::split_fee(1, &two_collectors()), vector[0, 0]);
    assert_eq!(fees::split_fee(100, &vector[]), vector[]);
    assert_eq!(
        fees::split_fee(u64::max_value!(), &vector[fees::collector(@0xA, 1_000_000)]),
        vector[u64::max_value!()],
    );
}

#[test]
fun split_never_pays_out_more_than_the_amount() {
    let amounts = vector[0, 1, 2, 3, 99, 1_000_003, u64::max_value!()];
    amounts.destroy!(|amount| {
        let mut paid = 0u128;
        fees::split_fee(amount, &two_collectors()).destroy!(|payout| {
            paid = paid + (payout as u128);
        });
        assert!(paid <= amount as u128);
    });
}

#[test]
fun performance_split_rounds_each_payout_down() {
    // 333,333 and 666,667 millionths of 10 are 3.33 and 6.67.
    assert_eq!(fees::split_performance_fee(10, &two_collectors()), vector[3, 6]);
}

#[test]
fun performance_split_accepts_a_payout_of_one_unit() {
    // 333,333 millionths of 4 is 1.33, the smallest payout that is not zero.
    assert_eq!(fees::split_performance_fee(4, &two_collectors()), vector[1, 2]);
}

#[test, expected_failure(abort_code = fees::EFeeShareTooLow, location = fees)]
fun performance_split_rejects_a_payout_that_rounds_to_zero() {
    // 333,333 millionths of 3 is 0.99.
    fees::split_performance_fee(3, &two_collectors());
}

#[test]
fun performance_split_of_a_zero_fee_pays_no_one() {
    assert_eq!(fees::split_performance_fee(0, &two_collectors()), vector[0, 0]);
}

#[test]
fun performance_split_among_no_recipients_pays_no_one() {
    assert_eq!(fees::split_performance_fee(10, &vector[]), vector[]);
    assert_eq!(fees::split_performance_fee(0, &vector[]), vector[]);
}

// === Accrual state ===

#[test]
fun accrual_charges_the_elapsed_time_and_advances_the_timestamp() {
    let mut state = new_state();
    let assets = 1_000_000_000_000;
    assert_eq!(state.accrue_management_fee(assets, 1_000 + MS_PER_YEAR), 20_000_000_000);
    assert_eq!(state.fees_timestamp_ms(), 1_000 + MS_PER_YEAR);
    // Nothing accrues twice for the same instant.
    assert_eq!(state.accrue_management_fee(assets, 1_000 + MS_PER_YEAR), 0);
    assert_eq!(state.accrue_management_fee(assets, 1_000 + MS_PER_YEAR + MS_PER_DAY), 54_794_520);
    assert_eq!(state.fees_timestamp_ms(), 1_000 + MS_PER_YEAR + MS_PER_DAY);
    destroy(state);
}

#[test]
fun accrual_is_capped_at_the_assets_it_is_charged_on() {
    let mut state = new_state();
    state.set_management_fee_bps(10_000);
    // 100% a year for two years would be twice the assets.
    assert_eq!(state.accrue_management_fee(1_000_000, 1_000 + 2 * MS_PER_YEAR), 1_000_000);
    assert_eq!(state.fees_timestamp_ms(), 1_000 + 2 * MS_PER_YEAR);
    destroy(state);
}

#[test]
fun accrual_equal_to_the_assets_is_charged_in_full() {
    let mut state = new_state();
    state.set_management_fee_bps(10_000);
    // 100% a year for one year is exactly the assets.
    assert_eq!(state.accrue_management_fee(1_000_000, 1_000 + MS_PER_YEAR), 1_000_000);
    destroy(state);
}

#[test]
fun accrual_below_one_unit_is_carried_as_an_amount() {
    let mut state = new_state();
    // 2% a year on 1,000,000,000 is 0.63 of a unit per second.
    assert_eq!(state.accrue_management_fee(1_000_000_000, 2_000), 0);
    // The time is spent; what it accrued waits in the remainder.
    assert_eq!(state.fees_timestamp_ms(), 2_000);
    assert!(state.management_fee_remainder() > 0);
    // The next second brings the total to 1.27: one unit is charged and 0.27 stays.
    assert_eq!(state.accrue_management_fee(1_000_000_000, 3_000), 1);
    assert_eq!(state.fees_timestamp_ms(), 3_000);
    assert_eq!(state.accrue_management_fee(1_000_000_000, 4_000), 0);
    assert_eq!(state.accrue_management_fee(1_000_000_000, 5_000), 1);
    destroy(state);
}

#[test]
fun carried_fraction_is_not_charged_again_on_larger_assets() {
    let mut state = new_state();
    // 18 days at 2% on 1,000 units accrue 0.99 of a unit: nothing is charged.
    assert_eq!(state.accrue_management_fee(1_000, 1_000 + 18 * MS_PER_DAY), 0);
    // The assets are now a billion times larger. No time has passed, so nothing is owed;
    // the 18 days are not charged again at the new size.
    assert_eq!(state.accrue_management_fee(1_000_000_000_000, 1_000 + 18 * MS_PER_DAY), 0);
    // One more millisecond on the larger assets accrues 0.63 of a unit, 1.62 with the rest.
    assert_eq!(state.accrue_management_fee(1_000_000_000_000, 1_001 + 18 * MS_PER_DAY), 1);
    destroy(state);
}

#[test]
fun carried_fraction_keeps_its_amount_through_a_rate_change() {
    let mut state = new_state();
    assert_eq!(state.accrue_management_fee(1_000_000_000, 2_000), 0);
    // The second already accrued 0.63 at 2%. At 100% the next second accrues 31.71.
    state.set_management_fee_bps(10_000);
    assert_eq!(state.accrue_management_fee(1_000_000_000, 3_000), 32);
    destroy(state);
}

#[test]
fun capped_accrual_clears_the_remainder() {
    let mut state = new_state();
    assert_eq!(state.accrue_management_fee(1_000_000_000, 2_000), 0);
    state.set_management_fee_bps(10_000);
    // Two years at 100% would be twice the assets: the charge stops at the assets.
    assert_eq!(state.accrue_management_fee(1_000, 2_000 + 2 * MS_PER_YEAR), 1_000);
    assert_eq!(state.management_fee_remainder(), 0);
    destroy(state);
}

#[test, expected_failure(abort_code = fees::EFeeOverflow, location = fees)]
fun accrual_whose_carried_remainder_overflows_u128_aborts() {
    let mut state = new_state();
    assert_eq!(state.accrue_management_fee(1_000_000_000, 2_000), 0);
    state.set_management_fee_bps(1);
    // One millisecond at 1 bp on u128's maximum fits u128; adding the remainder does not.
    state.accrue_management_fee(u128::max_value!(), 2_001);
    abort
}

#[test]
fun accrual_every_second_collects_what_one_accrual_would() {
    let mut state = new_state();
    let mut total = 0;
    1_000u64.do!(|second| {
        total = total + state.accrue_management_fee(1_000_000_000, 2_000 + second * 1_000);
    });
    assert_eq!(total, fees::management_fee(1_000_000_000, 200, 1_000_000));
    assert_eq!(total, 634);
    destroy(state);
}

#[test]
fun accrual_on_no_assets_or_at_a_zero_rate_moves_the_timestamp() {
    let mut state = new_state();
    assert_eq!(state.accrue_management_fee(0, 2_000), 0);
    assert_eq!(state.fees_timestamp_ms(), 2_000);
    state.set_management_fee_bps(0);
    assert_eq!(state.accrue_management_fee(1_000_000_000, 3_000), 0);
    assert_eq!(state.fees_timestamp_ms(), 3_000);
    destroy(state);
}

#[test]
fun accrual_before_a_rate_change_uses_the_old_rate() {
    let mut state = new_state();
    let assets = 1_000_000_000_000;
    let at_change = 1_000 + MS_PER_YEAR;
    // The caller accrues first, then switches the rate (D16).
    assert_eq!(state.accrue_management_fee(assets, at_change), 20_000_000_000);
    state.set_management_fee_bps(100);
    assert_eq!(state.management_fee_bps(), 100);
    assert_eq!(state.accrue_management_fee(assets, at_change + MS_PER_YEAR), 10_000_000_000);
    destroy(state);
}

#[test]
fun crystallization_charges_the_gain_and_moves_the_watermark_to_the_gross_price() {
    let mut state = new_state();
    let at = 1_000 + 30 * MS_PER_DAY;
    let fee = state.crystallize_performance_fee(1_200_000, 1_000_000, 6, at);
    assert_eq!(fee, 40_000);
    // The price of the same totals: 1e6 * 1,200,000 / 1,000,000.
    assert_eq!(state.high_watermark(), 1_200_000);
    assert_eq!(state.watermark_updated_ms(), at);
    destroy(state);
}

#[test]
fun crystallization_with_a_zero_rate_still_moves_the_watermark() {
    let mut state = new_state();
    state.set_performance_fee_rate(0);
    let at = 1_000 + 30 * MS_PER_DAY;
    assert_eq!(state.crystallize_performance_fee(1_200_000, 1_000_000, 6, at), 0);
    assert_eq!(state.high_watermark(), 1_200_000);
    destroy(state);
}

#[test, expected_failure(abort_code = fees::EWatermarkWindowNotElapsed, location = fees)]
fun crystallization_before_the_window_elapses_aborts() {
    let mut state = new_state();
    state.crystallize_performance_fee(1_200_000, 1_000_000, 6, 999 + 30 * MS_PER_DAY);
    abort
}

#[test, expected_failure(abort_code = fees::EWatermarkWindowNotElapsed, location = fees)]
fun crystallization_restarts_the_window() {
    let mut state = new_state();
    let at = 1_000 + 30 * MS_PER_DAY;
    state.crystallize_performance_fee(1_200_000, 1_000_000, 6, at);
    state.crystallize_performance_fee(1_500_000, 1_000_000, 6, at + 1);
    abort
}

#[test, expected_failure(abort_code = fees::ENoSharesOutstanding, location = fees)]
fun crystallization_without_outstanding_shares_aborts() {
    let mut state = new_state();
    // Assets reported with no shares outstanding belong to no holder.
    state.crystallize_performance_fee(1_000, 0, 6, 1_000 + 30 * MS_PER_DAY);
    abort
}

#[test, expected_failure(abort_code = fees::ENoGainAboveWatermark, location = fees)]
fun crystallization_at_the_watermark_aborts() {
    let mut state = new_state();
    state.crystallize_performance_fee(1_000_000, 1_000_000, 6, 1_000 + 30 * MS_PER_DAY);
    abort
}

#[test]
fun watermark_reset_returns_to_the_given_price_and_keeps_the_crystallization_time() {
    let mut state = new_state();
    let at = 1_000 + 30 * MS_PER_DAY;
    state.crystallize_performance_fee(1_200_000, 1_000_000, 6, at);
    assert_eq!(state.high_watermark(), 1_200_000);
    state.reset_high_watermark(PAR);
    assert_eq!(state.high_watermark(), PAR);
    assert_eq!(state.watermark_updated_ms(), at);
    destroy(state);
}

#[test]
fun setters_replace_rates_and_recipient_lists() {
    let mut state = new_state();
    state.set_management_fee_bps(10_000);
    state.set_performance_fee_rate(1_000_000);
    state.set_instant_redemption_fee_bps(10_000);
    state.set_fee_collectors(vector[fees::collector(@0xD, 1_000_000)]);
    state.set_performance_fee_recipients(two_collectors());
    assert_eq!(state.management_fee_bps(), 10_000);
    assert_eq!(state.performance_fee_rate(), 1_000_000);
    assert_eq!(state.instant_redemption_fee_bps(), 10_000);
    assert_eq!(*state.fee_collectors(), vector[fees::collector(@0xD, 1_000_000)]);
    assert_eq!(*state.performance_fee_recipients(), two_collectors());
    destroy(state);
}

#[test]
fun setters_report_whether_the_value_changed() {
    let mut state = new_state();
    assert!(state.set_performance_fee_rate(300_000));
    assert!(!state.set_performance_fee_rate(300_000));
    assert!(state.set_instant_redemption_fee_bps(75));
    assert!(!state.set_instant_redemption_fee_bps(75));
    assert!(state.set_fee_collectors(vector[fees::collector(@0xD, 1_000_000)]));
    assert!(!state.set_fee_collectors(vector[fees::collector(@0xD, 1_000_000)]));
    assert!(state.set_performance_fee_recipients(two_collectors()));
    assert!(!state.set_performance_fee_recipients(two_collectors()));
    destroy(state);
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun management_rate_cannot_be_set_above_full() {
    let mut state = new_state();
    state.set_management_fee_bps(10_001);
    abort
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun performance_rate_cannot_be_set_above_full() {
    let mut state = new_state();
    state.set_performance_fee_rate(1_000_001);
    abort
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun instant_rate_cannot_be_set_above_full() {
    let mut state = new_state();
    state.set_instant_redemption_fee_bps(10_001);
    abort
}

#[test, expected_failure(abort_code = fees::ENoCollectors, location = fees)]
fun fee_collectors_cannot_be_replaced_with_an_empty_list() {
    let mut state = new_state();
    state.set_fee_collectors(vector[]);
    abort
}

#[test, expected_failure(abort_code = fees::EInvalidPercentageTotal, location = fees)]
fun performance_recipients_must_total_the_whole() {
    let mut state = new_state();
    state.set_performance_fee_recipients(vector[fees::collector(@0xA, 1)]);
    abort
}
