// SPDX-License-Identifier: BUSL-1.1

/// Defines fee creation inputs, accounting state and calculation interfaces.
/// Separates management, performance and instant-redemption fees.
///
/// Units: management and instant-redemption rates are basis points (10,000 = 100%);
/// the performance rate and recipient percentages are millionths (1,000,000 = 100%).
/// Fees round down, except the instant-redemption fee, which rounds up.
///
/// Recipient lists may be empty only at creation, and the performance list only while the
/// performance rate is zero: a fee with no one to pay would move the watermark for nothing.
/// A replacement list must be nonempty and total 1,000,000. Every rule is checked again where
/// the vault takes the inputs, after the version check: the constructors here are not gated.
module upshift_vault::fees;

use upshift_vault::share_math;

use fun assert_valid_collector as Collector.assert_valid;
use fun assert_valid_params as FeeParams.assert_valid;

const BPS_DENOMINATOR: u64 = 10_000;
const RATE_DENOMINATOR: u64 = 1_000_000;
/// 365 days in milliseconds.
const MS_PER_YEAR: u128 = 31_536_000_000; // 365 days * 24 hours * 60 minutes * 60 seconds * 1000 milliseconds
/// Longest watermark window: 365 days. The window has no setter, so an unreachable value
/// would disable the performance fee for good.
const MAX_WATERMARK_WINDOW_MS: u64 = 31_536_000_000;

#[error(code = 0)]
const EZeroAddress: vector<u8> = b"Fee recipient must not be the zero address";
#[error(code = 1)]
const EInvalidPercentage: vector<u8> = b"Fee recipient percentage must be from 1 to 1,000,000";
#[error(code = 2)]
const ENoCollectors: vector<u8> = b"Fee recipient list must not be empty";
#[error(code = 3)]
const EInvalidPercentageTotal: vector<u8> = b"Fee recipient percentages must total 1,000,000";
#[error(code = 4)]
const ERateAboveFull: vector<u8> = b"Fee rate must not exceed 100%";
#[error(code = 5)]
const EFeeOverflow: vector<u8> = b"Fee calculation overflows";
#[error(code = 6)]
const EWatermarkWindowNotElapsed: vector<u8> = b"Watermark window has not elapsed";
#[error(code = 7)]
const ENoGainAboveWatermark: vector<u8> = b"Share price is not above the high watermark";
#[error(code = 8)]
const EWatermarkWindowTooLong: vector<u8> = b"Watermark window must not exceed 365 days";
#[error(code = 9)]
const ENoSharesOutstanding: vector<u8> = b"No shares are outstanding";
#[error(code = 10)]
const EFeeShareTooLow: vector<u8> =
    b"Each performance-fee recipient must receive at least one unit";
#[error(code = 11)]
const ENoPerformanceFeeRecipients: vector<u8> =
    b"A performance fee above zero needs at least one recipient";

/// Recipient and proportional payout weight; percentages are measured in millionths.
public struct Collector has copy, drop, store {
    addr: address,
    pct: u64,
}

/// Initial fee rates, watermark window and recipient lists.
/// Management/instant rates use basis points; performance rates use millionths.
/// Consumed by new_state at vault creation; the vault keeps a FeeState, not this value.
/// Without store, no object can hold it: it lasts only for the creating transaction.
public struct FeeParams has copy, drop {
    management_fee_bps: u64,
    /// Performance rate in millionths (1,000,000 = 100%).
    performance_fee_rate: u64,
    instant_redemption_fee_bps: u64,
    watermark_window_ms: u64,
    fee_collectors: vector<Collector>,
    performance_fee_recipients: vector<Collector>,
}

/// Vault-owned accrual state; all timestamps and durations use milliseconds.
public struct FeeState has store {
    management_fee_bps: u64,
    fees_timestamp_ms: u64,
    /// Management fee accrued and not yet charged because it is below one asset unit.
    /// Counted in parts of a unit: 10,000 * 365 days in milliseconds make one.
    management_fee_remainder: u128,
    /// Performance rate in millionths (1,000,000 = 100%).
    performance_fee_rate: u64,
    /// Gross pre-performance-fee price in asset units per 10^decimals shares.
    high_watermark: u128,
    watermark_updated_ms: u64,
    watermark_window_ms: u64,
    instant_redemption_fee_bps: u64,
    fee_collectors: vector<Collector>,
    performance_fee_recipients: vector<Collector>,
}

// === Construction and validation ===

/// Construct a recipient with a split percentage in millionths.
/// Aborts for a zero address or a percentage outside 1 to 1,000,000.
public fun collector(addr: address, pct: u64): Collector {
    let collector = Collector { addr, pct };
    collector.assert_valid();
    collector
}

/// Construct initial rates, watermark timing and fee recipient lists.
/// A list may be empty until its first update; a nonempty list must total 1,000,000.
/// Aborts for any rate above 100%, a watermark window above 365 days, or a performance rate
/// above zero with no performance-fee recipients.
public fun new_params(
    management_fee_bps: u64,
    performance_fee_rate: u64,
    instant_redemption_fee_bps: u64,
    watermark_window_ms: u64,
    fee_collectors: vector<Collector>,
    performance_fee_recipients: vector<Collector>,
): FeeParams {
    let params = FeeParams {
        management_fee_bps,
        performance_fee_rate,
        instant_redemption_fee_bps,
        watermark_window_ms,
        fee_collectors,
        performance_fee_recipients,
    };
    params.assert_valid();
    params
}

/// Initialize accrual timing and the gross high watermark from creation inputs.
/// Checks the inputs again: new_params is not version-gated, so an earlier version of it
/// could have built them.
public(package) fun new_state(params: FeeParams, initial_price: u128, now_ms: u64): FeeState {
    params.assert_valid();
    let FeeParams {
        management_fee_bps,
        performance_fee_rate,
        instant_redemption_fee_bps,
        watermark_window_ms,
        fee_collectors,
        performance_fee_recipients,
    } = params;
    FeeState {
        management_fee_bps,
        fees_timestamp_ms: now_ms,
        management_fee_remainder: 0,
        performance_fee_rate,
        high_watermark: initial_price,
        watermark_updated_ms: now_ms,
        watermark_window_ms,
        instant_redemption_fee_bps,
        fee_collectors,
        performance_fee_recipients,
    }
}

/// Validate a recipient list: nonempty, with percentages totalling 1,000,000.
/// Each recipient is checked again, as collector does: collector is not version-gated.
public(package) fun validate_collectors(collectors: &vector<Collector>) {
    assert!(!collectors.is_empty(), ENoCollectors);
    let mut total = 0u64;
    collectors.do_ref!(|collector| {
        collector.assert_valid();
        total = total + collector.pct;
    });
    assert!(total == RATE_DENOMINATOR, EInvalidPercentageTotal);
}

/// Abort unless the management rate is at most 100% per year.
/// A management fee above 100% per year could accrue more than the assets it is charged on,
/// and an extreme rate would make accrual abort, blocking the change that corrects it.
/// Package-visible so that a scheduled rate is rejected when it is scheduled, not only when
/// the setter runs after the delay.
public(package) fun assert_management_fee_bps(rate_bps: u64) {
    assert!(rate_bps <= BPS_DENOMINATOR, ERateAboveFull);
}

/// Return the recipient's address.
public fun addr(collector: &Collector): address {
    collector.addr
}

/// Return the recipient's share in millionths (1,000,000 = 100%).
public fun pct(collector: &Collector): u64 {
    collector.pct
}

/// Return whether any recipient in the list has this address.
public(package) fun contains_address(collectors: &vector<Collector>, addr: address): bool {
    collectors.any!(|collector| collector.addr == addr)
}

// === Calculations ===

/// Calculate a fee on gains above the gross watermark; the rate is in millionths.
/// Returns zero when total assets do not exceed the watermark value of the supply.
/// Aborts if the asset fee does not fit u64.
public(package) fun performance_fee(
    total_assets: u128,
    total_supply: u64,
    high_watermark: u128,
    decimals: u8,
    rate: u64,
): u64 {
    let watermark_assets = mul(high_watermark, total_supply as u128) / 10u128.pow(decimals);
    if (total_assets <= watermark_assets) return 0;
    let gain = total_assets - watermark_assets;
    narrow(mul(gain, rate as u128) / (RATE_DENOMINATOR as u128))
}

/// Calculate gross assets * basis points / 10,000, rounded up.
/// Aborts if the asset fee does not fit u64.
public(package) fun instant_redemption_fee(gross_assets: u64, rate_bps: u64): u64 {
    let product = (gross_assets as u128) * (rate_bps as u128);
    narrow(product.div_ceil(BPS_DENOMINATOR as u128))
}

/// Return rounded-down payouts in collector order; leave dust in the collectable pool.
public(package) fun split_fee(amount: u64, collectors: &vector<Collector>): vector<u64> {
    collectors.map_ref!(|collector| amount.mul_div(collector.pct, RATE_DENOMINATOR))
}

/// Add up the payouts of a split. Aborts if the total does not fit u64.
public(package) fun total(payouts: &vector<u64>): u64 {
    let mut total = 0;
    payouts.do_ref!(|payout| total = total + *payout);
    total
}

/// Split a performance fee like split_fee; the remainder stays with the vault's holders.
/// A fee of zero pays no one. Aborts if a fee leaves any recipient's payout at zero.
public(package) fun split_performance_fee(
    amount: u64,
    recipients: &vector<Collector>,
): vector<u64> {
    let payouts = split_fee(amount, recipients);
    assert!(amount == 0 || payouts.all!(|payout| *payout > 0), EFeeShareTooLow);
    payouts
}

// === State changes ===

/// Return accrued fees and advance the accrual timestamp; the caller updates the pool.
/// The elapsed time is charged on `total_assets` at the current rate. What that leaves
/// below one unit is kept as an amount and added to the next charge, so charging often
/// loses nothing to rounding, and time already charged is never priced again on assets
/// that arrive later.
/// The fee is at most the assets it is charged on: a pool larger than the vault's assets
/// could never be collected, however long the gap since the last charge.
public(package) fun accrue_management_fee(
    state: &mut FeeState,
    total_assets: u128,
    now_ms: u64,
): u64 {
    let elapsed_ms = now_ms - state.fees_timestamp_ms;
    state.fees_timestamp_ms = now_ms;
    let unit = MS_PER_YEAR * (BPS_DENOMINATOR as u128);
    let accrued = mul(mul(total_assets, state.management_fee_bps as u128), elapsed_ms as u128)
        .checked_add(state.management_fee_remainder)
        .destroy_or!(abort EFeeOverflow);
    let fee = accrued / unit;
    if (fee >= total_assets) {
        state.management_fee_remainder = 0;
        return narrow(total_assets)
    };
    state.management_fee_remainder = accrued % unit;
    narrow(fee)
}

/// Calculate performance fees and advance the watermark to the gross pre-fee price.
/// The price is derived here from the totals the gain is measured on, so the two cannot disagree.
/// The watermark is stored rounded up: rounded down, the next charge would take again the part
/// of this gain below one price unit, which at low decimals is most of a unit of price.
/// With no shares outstanding there is no holder whose gain to charge.
/// Aborts before the watermark window elapses, with no shares outstanding, without a price
/// above the watermark, or where share_math::share_price aborts.
public(package) fun crystallize_performance_fee(
    state: &mut FeeState,
    total_assets: u128,
    total_supply: u64,
    decimals: u8,
    now_ms: u64,
): u64 {
    assert!(
        now_ms - state.watermark_updated_ms >= state.watermark_window_ms,
        EWatermarkWindowNotElapsed,
    );
    assert!(total_supply > 0, ENoSharesOutstanding);
    let share_price = share_math::share_price(total_assets, total_supply, decimals);
    assert!(share_price > state.high_watermark, ENoGainAboveWatermark);
    let fee = performance_fee(
        total_assets,
        total_supply,
        state.high_watermark,
        decimals,
        state.performance_fee_rate,
    );
    state.high_watermark = share_math::share_price_rounded_up(total_assets, total_supply, decimals);
    state.watermark_updated_ms = now_ms;
    fee
}

/// Start the watermark again from `par` for a vault that has no shares outstanding.
/// The time of the last crystallization is left as it is.
public(package) fun reset_high_watermark(state: &mut FeeState, par: u128) {
    state.high_watermark = par;
}

public(package) fun set_management_fee_bps(state: &mut FeeState, value: u64) {
    assert_management_fee_bps(value);
    state.management_fee_bps = value;
}

/// Returns whether the rate changed. Aborts for a rate above zero while no recipient is set.
public(package) fun set_performance_fee_rate(state: &mut FeeState, value: u64): bool {
    assert_performance_fee_rate(value);
    assert_performance_fee_payable(value, &state.performance_fee_recipients);
    let changed = state.performance_fee_rate != value;
    state.performance_fee_rate = value;
    changed
}

/// Returns whether the rate changed.
public(package) fun set_instant_redemption_fee_bps(state: &mut FeeState, value: u64): bool {
    assert_instant_redemption_fee_bps(value);
    let changed = state.instant_redemption_fee_bps != value;
    state.instant_redemption_fee_bps = value;
    changed
}

/// Returns whether the list changed.
public(package) fun set_fee_collectors(state: &mut FeeState, value: vector<Collector>): bool {
    validate_collectors(&value);
    let changed = state.fee_collectors != value;
    state.fee_collectors = value;
    changed
}

/// Returns whether the list changed.
public(package) fun set_performance_fee_recipients(
    state: &mut FeeState,
    value: vector<Collector>,
): bool {
    validate_collectors(&value);
    let changed = state.performance_fee_recipients != value;
    state.performance_fee_recipients = value;
    changed
}

// === Reads ===

/// Return the yearly management-fee rate in basis points.
public fun management_fee_bps(state: &FeeState): u64 {
    state.management_fee_bps
}

/// Return the Unix time in milliseconds up to which the management fee has accrued.
public fun fees_timestamp_ms(state: &FeeState): u64 {
    state.fees_timestamp_ms
}

/// Return the accrued management fee below one asset unit, in parts of a unit:
/// 10,000 * 365 days in milliseconds make one.
public fun management_fee_remainder(state: &FeeState): u128 {
    state.management_fee_remainder
}

/// Return the performance-fee rate in millionths (1,000,000 = 100%).
public fun performance_fee_rate(state: &FeeState): u64 {
    state.performance_fee_rate
}

/// Return the gross high watermark in asset base units per 10^decimals shares.
/// Stored rounded up after a performance fee is charged.
public fun high_watermark(state: &FeeState): u128 {
    state.high_watermark
}

/// Return the Unix time in milliseconds of the last performance-fee charge, or of creation before any; a reset of the watermark to par leaves it unchanged.
public fun watermark_updated_ms(state: &FeeState): u64 {
    state.watermark_updated_ms
}

/// Return the minimum time in milliseconds between two performance-fee charges.
public fun watermark_window_ms(state: &FeeState): u64 {
    state.watermark_window_ms
}

/// Return the instant-redemption fee rate in basis points; the fee rounds up.
public fun instant_redemption_fee_bps(state: &FeeState): u64 {
    state.instant_redemption_fee_bps
}

/// Return the management and instant-redemption fee recipients; empty until first set.
public fun fee_collectors(state: &FeeState): &vector<Collector> {
    &state.fee_collectors
}

/// Return the performance-fee recipients; empty only while the rate is zero.
public fun performance_fee_recipients(state: &FeeState): &vector<Collector> {
    &state.performance_fee_recipients
}

// === Private helpers ===

fun assert_valid_collector(collector: &Collector) {
    assert!(collector.addr != @0x0, EZeroAddress);
    assert!(collector.pct >= 1 && collector.pct <= RATE_DENOMINATOR, EInvalidPercentage);
}

fun assert_valid_params(params: &FeeParams) {
    assert_management_fee_bps(params.management_fee_bps);
    assert_performance_fee_rate(params.performance_fee_rate);
    assert_instant_redemption_fee_bps(params.instant_redemption_fee_bps);
    assert!(params.watermark_window_ms <= MAX_WATERMARK_WINDOW_MS, EWatermarkWindowTooLong);
    let (collectors, recipients) = (&params.fee_collectors, &params.performance_fee_recipients);
    if (!collectors.is_empty()) validate_collectors(collectors);
    if (!recipients.is_empty()) validate_collectors(recipients);
    assert_performance_fee_payable(params.performance_fee_rate, recipients);
}

/// A performance fee above 100% would pay out more than the gain.
fun assert_performance_fee_rate(rate: u64) {
    assert!(rate <= RATE_DENOMINATOR, ERateAboveFull);
}

/// A rate above zero with no recipient would let anyone crystallize a fee that pays no one.
fun assert_performance_fee_payable(rate: u64, recipients: &vector<Collector>) {
    assert!(rate == 0 || !recipients.is_empty(), ENoPerformanceFeeRecipients);
}

/// An instant-redemption fee above 100% would exceed the gross amount redeemed.
fun assert_instant_redemption_fee_bps(rate_bps: u64) {
    assert!(rate_bps <= BPS_DENOMINATOR, ERateAboveFull);
}

fun mul(x: u128, y: u128): u128 {
    x.checked_mul(y).destroy_or!(abort EFeeOverflow)
}

fun narrow(value: u128): u64 {
    value.try_as_u64().destroy_or!(abort EFeeOverflow)
}
