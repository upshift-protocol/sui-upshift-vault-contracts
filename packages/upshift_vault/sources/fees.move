/// Defines fee creation inputs, accounting state and calculation interfaces.
/// Separates management, performance and instant-redemption fees.
///
/// Units: management and instant-redemption rates are basis points (10,000 = 100%);
/// the performance rate and recipient percentages are millionths (1,000,000 = 100%).
/// Fees round down, except the instant-redemption fee, which rounds up.
///
/// Recipient lists may be empty only at creation, and the performance list only while the
/// performance rate is zero: a fee with no one to pay would move the watermark for nothing.
/// A replacement list must be nonempty and total 1,000,000; each Collector is valid by
/// construction.
module upshift_vault::fees;

use upshift_vault::share_math;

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
    assert!(addr != @0x0, EZeroAddress);
    assert!(pct >= 1 && pct <= RATE_DENOMINATOR, EInvalidPercentage);
    Collector { addr, pct }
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
    assert_management_fee_bps(management_fee_bps);
    assert_performance_fee_rate(performance_fee_rate);
    assert_instant_redemption_fee_bps(instant_redemption_fee_bps);
    assert!(watermark_window_ms <= MAX_WATERMARK_WINDOW_MS, EWatermarkWindowTooLong);
    if (!fee_collectors.is_empty()) validate_collectors(&fee_collectors);
    if (!performance_fee_recipients.is_empty()) validate_collectors(&performance_fee_recipients);
    assert_performance_fee_payable(performance_fee_rate, &performance_fee_recipients);
    FeeParams {
        management_fee_bps,
        performance_fee_rate,
        instant_redemption_fee_bps,
        watermark_window_ms,
        fee_collectors,
        performance_fee_recipients,
    }
}

/// Initialize accrual timing and the gross high watermark from creation inputs.
public(package) fun new_state(params: FeeParams, initial_price: u128, now_ms: u64): FeeState {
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
        performance_fee_rate,
        high_watermark: initial_price,
        watermark_updated_ms: now_ms,
        watermark_window_ms,
        instant_redemption_fee_bps,
        fee_collectors,
        performance_fee_recipients,
    }
}

/// Validate a replacement recipient list: nonempty, with percentages totalling 1,000,000.
/// Addresses and individual percentages are checked when each Collector is constructed.
public(package) fun validate_collectors(collectors: &vector<Collector>) {
    assert!(!collectors.is_empty(), ENoCollectors);
    let mut total = 0u64;
    collectors.do_ref!(|collector| total = total + collector.pct);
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

public fun addr(collector: &Collector): address {
    collector.addr
}

public fun pct(collector: &Collector): u64 {
    collector.pct
}

/// Return whether any recipient in the list has this address.
public(package) fun contains_address(collectors: &vector<Collector>, addr: address): bool {
    collectors.any!(|collector| collector.addr == addr)
}

// === Calculations ===

/// Calculate annualized NAV * rate * elapsed / (10,000 * 365 days), rounded down.
/// Aborts if the asset fee does not fit u64.
public(package) fun management_fee(total_assets: u128, rate_bps: u64, elapsed_ms: u64): u64 {
    let annual = mul(total_assets, rate_bps as u128);
    narrow(mul(annual, elapsed_ms as u128) / (MS_PER_YEAR * (BPS_DENOMINATOR as u128)))
}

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
/// The timestamp advances by the time that the whole units charged pay for. Time whose fee
/// is still below one unit is carried to the next call, so charging often loses nothing to
/// rounding. With a rate of zero or no assets nothing can accrue, and the timestamp moves
/// to `now_ms`.
/// The fee is at most the assets it is charged on: a pool larger than the vault's assets
/// could never be collected, however long the gap since the last charge.
public(package) fun accrue_management_fee(
    state: &mut FeeState,
    total_assets: u128,
    now_ms: u64,
): u64 {
    let elapsed_ms = now_ms - state.fees_timestamp_ms;
    let fee = management_fee(total_assets, state.management_fee_bps, elapsed_ms);
    // Assets times rate: what a whole year at 10,000 bps would accrue.
    let yearly = mul(total_assets, state.management_fee_bps as u128);
    if (yearly == 0 || (fee as u128) >= total_assets) {
        state.fees_timestamp_ms = now_ms;
        return (fee as u128).min(total_assets) as u64
    };
    // Rounded up, so that no part of a millisecond is ever charged twice.
    let paid_ms = mul(fee as u128, MS_PER_YEAR * (BPS_DENOMINATOR as u128)).div_ceil(yearly);
    state.fees_timestamp_ms = state.fees_timestamp_ms + (paid_ms as u64);
    fee
}

/// End the accrual period at `now_ms`, writing off time whose fee is still below one unit.
/// Called when the rate changes, so that the new rate never applies to earlier time.
public(package) fun close_management_fee_period(state: &mut FeeState, now_ms: u64) {
    state.fees_timestamp_ms = now_ms;
}

/// Calculate performance fees and advance the watermark to the gross pre-fee price.
/// The price is derived here from the totals the gain is measured on, so the two cannot disagree.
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
    state.high_watermark = share_price;
    state.watermark_updated_ms = now_ms;
    fee
}

/// Return what settling the performance fee now would pay each recipient, in recipient order.
/// Empty when there is nothing to settle: no shares outstanding, no price above the
/// watermark, a fee of zero, or a fee too small to pay every recipient at least one unit.
/// Unlike crystallize_performance_fee, the watermark window is not consulted.
public(package) fun performance_fee_due(
    state: &FeeState,
    total_assets: u128,
    total_supply: u64,
    decimals: u8,
): vector<u64> {
    if (total_supply == 0) return vector[];
    let share_price = share_math::share_price(total_assets, total_supply, decimals);
    if (share_price <= state.high_watermark) return vector[];
    let fee = performance_fee(
        total_assets,
        total_supply,
        state.high_watermark,
        decimals,
        state.performance_fee_rate,
    );
    let payouts = split_fee(fee, &state.performance_fee_recipients);
    if (fee == 0 || payouts.any!(|payout| *payout == 0)) return vector[];
    payouts
}

/// Settle the fee that performance_fee_due reports and advance the watermark to the gross
/// pre-fee price. Called before new shares are minted, so that a depositor does not pay for
/// gains made before entering. Returns the payouts; empty when nothing was settled.
public(package) fun settle_performance_fee(
    state: &mut FeeState,
    total_assets: u128,
    total_supply: u64,
    decimals: u8,
    now_ms: u64,
): vector<u64> {
    let payouts = state.performance_fee_due(total_assets, total_supply, decimals);
    if (!payouts.is_empty()) {
        state.high_watermark = share_math::share_price(total_assets, total_supply, decimals);
        state.watermark_updated_ms = now_ms;
    };
    payouts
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

public fun management_fee_bps(state: &FeeState): u64 {
    state.management_fee_bps
}

public fun fees_timestamp_ms(state: &FeeState): u64 {
    state.fees_timestamp_ms
}

public fun performance_fee_rate(state: &FeeState): u64 {
    state.performance_fee_rate
}

public fun high_watermark(state: &FeeState): u128 {
    state.high_watermark
}

public fun watermark_updated_ms(state: &FeeState): u64 {
    state.watermark_updated_ms
}

public fun watermark_window_ms(state: &FeeState): u64 {
    state.watermark_window_ms
}

public fun instant_redemption_fee_bps(state: &FeeState): u64 {
    state.instant_redemption_fee_bps
}

public fun fee_collectors(state: &FeeState): &vector<Collector> {
    &state.fee_collectors
}

public fun performance_fee_recipients(state: &FeeState): &vector<Collector> {
    &state.performance_fee_recipients
}

// === Private helpers ===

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
