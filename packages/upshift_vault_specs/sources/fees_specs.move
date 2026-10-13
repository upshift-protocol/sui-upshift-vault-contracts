/// Proves the fee calculations that do not depend on the share price, and that no rate ever
/// exceeds 100%. The performance fee and the watermark are in `watermark_specs`.
module upshift_vault_specs::fees_specs;

use upshift_vault::fees::{Self, Collector, FeeState};

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, clone, ensures, forall};

#[mode(spec), ext(spec_only)]
const BPS_DENOMINATOR: u64 = 10_000;
#[mode(spec), ext(spec_only)]
const RATE_DENOMINATOR: u64 = 1_000_000;
/// What makes one asset unit of management fee: 10,000 basis points * 365 days in milliseconds.
#[mode(spec), ext(spec_only)]
const MANAGEMENT_FEE_UNIT: u64 = 10_000 * 31_536_000_000;

// === Rate bounds ===

/// Rates never exceed 100%: 10,000 basis points for the management and instant-redemption
/// fees, 1,000,000 millionths for the performance fee.
/// The prover assumes this of every FeeState a spec receives and checks it of every FeeState
/// a spec returns or holds by `&mut`. The specs below cover every function of `fees` that
/// returns or mutates a FeeState, so no path can break it.
/// Marked pure because pure helpers over a type that holds a FeeState call it.
#[mode(spec), ext(spec_only(inv_target = upshift_vault::fees::FeeState), pure)]
public fun fee_state_inv(self: &FeeState): bool {
    self.management_fee_bps() <= BPS_DENOMINATOR &&
    self.instant_redemption_fee_bps() <= BPS_DENOMINATOR &&
    self.performance_fee_rate() <= RATE_DENOMINATOR
}

/// A state built from validated parameters starts within the rate bounds.
/// FeeParams has no accessors, so the bounds are proven for new_params followed by new_state;
/// new_params is the only way to obtain a FeeParams.
#[mode(spec), ext(spec(prove, ignore_abort))]
fun new_state_spec(
    management_fee_bps: u64,
    performance_fee_rate: u64,
    instant_redemption_fee_bps: u64,
    watermark_window_ms: u64,
    fee_collectors: vector<Collector>,
    performance_fee_recipients: vector<Collector>,
    initial_price: u128,
    now_ms: u64,
): FeeState {
    let params = fees::new_params(
        management_fee_bps,
        performance_fee_rate,
        instant_redemption_fee_bps,
        watermark_window_ms,
        fee_collectors,
        performance_fee_recipients,
    );
    params.new_state(initial_price, now_ms)
}

/// Setting the management rate aborts only above 100%.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::set_management_fee_bps))]
fun set_management_fee_bps_spec(state: &mut FeeState, value: u64) {
    asserts(value <= BPS_DENOMINATOR);
    state.set_management_fee_bps(value);
    ensures(state.management_fee_bps() == value);
}

/// Setting the performance rate aborts only above 100%, or above zero with no recipient.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::set_performance_fee_rate))]
fun set_performance_fee_rate_spec(state: &mut FeeState, value: u64): bool {
    asserts(value <= RATE_DENOMINATOR);
    asserts(value == 0 || !state.performance_fee_recipients().is_empty());
    let changed = state.set_performance_fee_rate(value);
    ensures(state.performance_fee_rate() == value);
    changed
}

/// Setting the instant-redemption rate aborts only above 100%.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::set_instant_redemption_fee_bps))]
fun set_instant_redemption_fee_bps_spec(state: &mut FeeState, value: u64): bool {
    asserts(value <= BPS_DENOMINATOR);
    let changed = state.set_instant_redemption_fee_bps(value);
    ensures(state.instant_redemption_fee_bps() == value);
    changed
}

/// Replacing the fee collectors keeps the rate bounds.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::set_fee_collectors))]
fun set_fee_collectors_spec(state: &mut FeeState, value: vector<Collector>): bool {
    state.set_fee_collectors(value)
}

/// Replacing the performance-fee recipients keeps the rate bounds.
#[
    mode(spec),
    ext(spec(prove, ignore_abort, target = upshift_vault::fees::set_performance_fee_recipients)),
]
fun set_performance_fee_recipients_spec(state: &mut FeeState, value: vector<Collector>): bool {
    state.set_performance_fee_recipients(value)
}

/// Resetting the watermark never aborts and keeps the rate bounds.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::reset_high_watermark))]
fun reset_high_watermark_spec(state: &mut FeeState, par: u128) {
    state.reset_high_watermark(par);
    ensures(state.high_watermark() == par);
}

// === Calculations ===

/// The instant-redemption fee is gross * rate / 10,000 rounded up. At a rate of at most 100%
/// it never aborts and is at most the gross amount; above 100% it aborts only when the fee
/// does not fit u64.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::instant_redemption_fee))]
fun instant_redemption_fee_spec(gross_assets: u64, rate_bps: u64): u64 {
    let denominator = BPS_DENOMINATOR.to_int();
    let rounded_up = gross_assets
        .to_int()
        .mul(rate_bps.to_int())
        .add(denominator.sub(1u64.to_int()))
        .div(denominator);
    asserts(rate_bps <= BPS_DENOMINATOR || rounded_up.lte(std::u64::max_value!().to_int()));
    let fee = fees::instant_redemption_fee(gross_assets, rate_bps);
    ensures(fee.to_int() == rounded_up);
    ensures(rate_bps > BPS_DENOMINATOR || fee <= gross_assets);
    fee
}

/// The management fee is assets * rate * elapsed / (10,000 * one year) rounded down. It
/// aborts only when a product does not fit u128 or the fee does not fit u64.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::management_fee))]
fun management_fee_spec(total_assets: u128, rate_bps: u64, elapsed_ms: u64): u64 {
    let (max_u64, max_u128) = (std::u64::max_value!().to_int(), std::u128::max_value!().to_int());
    let annual = total_assets.to_int().mul(rate_bps.to_int());
    let product = annual.mul(elapsed_ms.to_int());
    let rounded_down = product.div(MANAGEMENT_FEE_UNIT.to_int());
    asserts(annual.lte(max_u128));
    asserts(product.lte(max_u128));
    asserts(rounded_down.lte(max_u64));
    let fee = fees::management_fee(total_assets, rate_bps, elapsed_ms);
    ensures(fee.to_int() == rounded_down);
    fee
}

/// The share of a collector, in millionths.
#[mode(spec), ext(spec_only, pure)]
fun collector_pct(collector: &Collector): u64 {
    collector.pct()
}

/// Whether payout `k`, when there is one, is at most the amount times that collector's share:
/// payouts[k] * 1,000,000 <= amount * share.
#[mode(spec), ext(spec_only, pure)]
fun is_bounded_payout(
    k: u64,
    amount: u64,
    collectors: &vector<Collector>,
    payouts: &vector<u64>,
): bool {
    k >= payouts.length() || k >= collectors.length() ||
    (payouts[k] as u128) * (RATE_DENOMINATOR as u128) <=
    (amount as u128) * (collectors[k].pct() as u128)
}

/// Holds before every step of the loop in split_fee: one payout for each collector read so
/// far, each within its bound.
#[mode(spec), ext(spec_only(loop_inv(target = upshift_vault::fees::split_fee)), pure)]
fun split_fee_loop_inv(
    amount: u64,
    collectors: &vector<Collector>,
    r: &vector<u64>,
    i: u64,
    stop: u64,
): bool {
    i <= stop && stop == collectors.length() && r.length() == i &&
    forall!<u64>(|k| is_bounded_payout(*k, amount, collectors, r))
}

/// A split pays one amount for each collector, each at most the amount times that
/// collector's share.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::split_fee))]
fun split_fee_spec(amount: u64, collectors: &vector<Collector>): vector<u64> {
    let payouts = fees::split_fee(amount, collectors);
    ensures(payouts.length() == collectors.length());
    ensures(forall!<u64>(|k| is_bounded_payout(*k, amount, collectors, &payouts)));
    payouts
}

// === State changes ===

/// Accrual moves the timestamp to now and charges at most the assets. Below that cap the fee
/// and the carried remainder add up to exactly what accrued, and the remainder is less than
/// one unit; at the cap the remainder is zero.
/// It aborts only when now is before the last accrual, when a product or the accrued sum does
/// not fit u128, or when the fee does not fit u64.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::accrue_management_fee))]
fun accrue_management_fee_spec(state: &mut FeeState, total_assets: u128, now_ms: u64): u64 {
    let old_state = clone!(state);
    let (max_u64, max_u128) = (std::u64::max_value!().to_int(), std::u128::max_value!().to_int());
    let (assets, unit) = (total_assets.to_int(), MANAGEMENT_FEE_UNIT.to_int());
    let annual = assets.mul(old_state.management_fee_bps().to_int());
    let product = annual.mul(now_ms.to_int().sub(old_state.fees_timestamp_ms().to_int()));
    let accrued = product.add(old_state.management_fee_remainder().to_int());
    asserts(now_ms >= old_state.fees_timestamp_ms());
    asserts(annual.lte(max_u128));
    asserts(product.lte(max_u128));
    asserts(accrued.lte(max_u128));
    asserts(accrued.div(unit).lte(max_u64) || assets.lte(max_u64));
    let fee = state.accrue_management_fee(total_assets, now_ms);
    let remainder = state.management_fee_remainder().to_int();
    ensures(state.fees_timestamp_ms() == now_ms);
    ensures(fee.to_int().lte(assets));
    ensures(remainder.lt(unit));
    ensures(fee.to_int().gte(assets) || fee.to_int().mul(unit).add(remainder) == accrued);
    ensures(fee.to_int().lt(assets) || remainder == 0u64.to_int());
    fee
}
