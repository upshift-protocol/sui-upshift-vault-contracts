/// Defines fee configuration, accounting state and calculation interfaces.
/// Separates management, performance and instant-redemption fees.
#[allow(unused_field)]
module upshift_vault::fees;

/// Recipient and proportional payout weight; percentages are measured in millionths.
public struct Collector has copy, drop, store {
    addr: address,
    pct: u64,
}

/// Initial fee rates, watermark window and recipient lists.
/// Management/instant rates use basis points; performance rates use millionths.
public struct FeeConfig has copy, drop, store {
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

/// Construct a recipient with a split percentage in millionths.
/// Aborts for a zero address or zero percentage.
public fun collector(_addr: address, _pct: u64): Collector {
    abort
}

/// Construct initial rates, watermark timing and fee recipient lists.
public fun new_config(
    _management_fee_bps: u64,
    _performance_fee_rate: u64,
    _instant_redemption_fee_bps: u64,
    _watermark_window_ms: u64,
    _fee_collectors: vector<Collector>,
    _performance_fee_recipients: vector<Collector>,
): FeeConfig {
    abort
}

/// Initialize accrual timing and the gross high watermark from creation inputs.
public(package) fun new_state(_config: FeeConfig, _initial_price: u128, _now_ms: u64): FeeState {
    abort
}

/// Validate nonempty recipients, nonzero addresses and positive percentages.
/// Aborts unless the percentages total 1,000,000.
public fun validate_collectors(_collectors: &vector<Collector>) {
    abort
}

public fun addr(_collector: &Collector): address {
    abort
}

public fun pct(_collector: &Collector): u64 {
    abort
}

/// Calculate annualized NAV * rate * elapsed / (10,000 * 365 days), rounded down.
/// Aborts if the asset fee does not fit u64.
public fun management_fee(_total_assets: u128, _rate_bps: u64, _elapsed_ms: u64): u64 {
    abort
}

/// Calculate a fee on gains above the gross watermark; the rate is in millionths.
/// Aborts if the asset fee does not fit u64.
public fun performance_fee(
    _total_assets: u128,
    _total_supply: u64,
    _high_watermark: u128,
    _decimals: u8,
    _rate: u64,
): u64 {
    abort
}

/// Calculate gross assets * basis points / 10,000, rounded up.
/// Aborts if the asset fee does not fit u64.
public fun instant_redemption_fee(_gross_assets: u64, _rate_bps: u64): u64 {
    abort
}

/// Return rounded-down payouts in collector order; leave dust in the collectable pool.
public fun split_fee(_amount: u64, _collectors: &vector<Collector>): vector<u64> {
    abort
}

/// Return accrued fees and advance the accrual timestamp; the caller updates the pool.
public(package) fun accrue_management_fee(
    _state: &mut FeeState,
    _total_assets: u128,
    _now_ms: u64,
): u64 {
    abort
}

/// Calculate performance fees and advance the watermark to the gross pre-fee price.
/// Aborts before the watermark window elapses or without a price above the watermark.
public(package) fun crystallize_performance_fee(
    _state: &mut FeeState,
    _total_assets: u128,
    _total_supply: u64,
    _share_price: u128,
    _decimals: u8,
    _now_ms: u64,
): u64 {
    abort
}

public fun management_fee_bps(_state: &FeeState): u64 {
    abort
}

public fun fees_timestamp_ms(_state: &FeeState): u64 {
    abort
}

public fun performance_fee_rate(_state: &FeeState): u64 {
    abort
}

public fun high_watermark(_state: &FeeState): u128 {
    abort
}

public fun watermark_updated_ms(_state: &FeeState): u64 {
    abort
}

public fun watermark_window_ms(_state: &FeeState): u64 {
    abort
}

public fun instant_redemption_fee_bps(_state: &FeeState): u64 {
    abort
}

public fun fee_collectors(_state: &FeeState): &vector<Collector> {
    abort
}

public fun performance_fee_recipients(_state: &FeeState): &vector<Collector> {
    abort
}

public(package) fun set_management_fee_bps(_state: &mut FeeState, _value: u64) {
    abort
}

public(package) fun set_performance_fee_rate(_state: &mut FeeState, _value: u64) {
    abort
}

public(package) fun set_instant_redemption_fee_bps(_state: &mut FeeState, _value: u64) {
    abort
}

public(package) fun set_fee_collectors(_state: &mut FeeState, _value: vector<Collector>) {
    abort
}

public(package) fun set_performance_fee_recipients(
    _state: &mut FeeState,
    _value: vector<Collector>,
) {
    abort
}
