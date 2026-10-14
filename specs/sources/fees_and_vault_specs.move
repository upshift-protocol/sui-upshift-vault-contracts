/// Specs of `fees` and of the `vault` functions that move funds.
///
/// `fees`: the instant-redemption and management fees, the split of a fee among its
/// collectors, the performance fee and the watermark, and that a fee state stays valid: no
/// rate above 100%, and collector shares that add up to 100%.
///
/// `vault`: how each ledger field changes when the call succeeds, what a deposit mints and a
/// redemption pays, and that neither lowers the price for the other holders. Abort conditions
/// of the vault functions are not specified. Every vault spec assumes that the TreasuryCap is
/// attached to the vault, as it is from creation on, and proves that it still is afterwards:
/// reading the supply aborts without it.
///
/// The two are in one module on purpose: the prover uses the proven spec of a function that
/// has a loop only inside the module that declares it, and an assumed spec likewise, and the
/// vault functions call such fee functions. One spec here is assumed, not proven: `pow_spec`,
/// about the standard library. The share price and everything about the performance fee rely
/// on it.
module upshift_vault_specs::fees_and_vault_specs;

use std::integer::Integer;
use sui::{balance::Balance, clock::Clock, coin::Coin};
use upshift_vault::{
    auth::Auth,
    fees::{Self, Collector, FeeState},
    registry::Registry,
    roles::OperatorRole,
    share_math,
    vault::Vault,
    withdrawal::WithdrawalRequest
};

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, clone, ensures, forall, requires};
#[mode(spec), ext(spec_only)]
use prover::vector_iter::{sum, sum_map, sum_map_range, sum_range};

#[mode(spec), ext(spec_only)]
const BPS_DENOMINATOR: u64 = 10_000;
#[mode(spec), ext(spec_only)]
const RATE_DENOMINATOR: u64 = 1_000_000;
/// What makes one asset unit of management fee: 10,000 basis points * 365 days in milliseconds.
#[mode(spec), ext(spec_only)]
const MANAGEMENT_FEE_UNIT: u64 = 10_000 * 31_536_000_000;

// === What every fee state satisfies ===

/// The share of a collector, in millionths.
#[mode(spec), ext(spec_only, pure)]
fun collector_pct(collector: &Collector): u64 {
    collector.pct()
}

/// The shares of a list of collectors, added up. Every spec that speaks of this total calls
/// this one function, so that the prover sees the same term everywhere.
#[mode(spec), ext(spec_only, pure, uninterpreted)]
fun shares_total(collectors: &vector<Collector>): Integer {
    sum_map!<Collector, u64>(collectors, |c| collector_pct(c))
}

/// Whether a list of collectors is empty or its shares add up to 100%.
#[mode(spec), ext(spec_only, pure)]
fun is_whole_or_empty(collectors: &vector<Collector>): bool {
    collectors.is_empty() || shares_total(collectors) == RATE_DENOMINATOR.to_int()
}

/// Whether no rate exceeds 100% (10,000 basis points for the management and
/// instant-redemption fees, 1,000,000 millionths for the performance fee) and each list of
/// collectors is empty or has shares that add up to 100%.
/// Every fee state satisfies this: the spec of the function that builds one proves it of the
/// result, and the spec of each function that changes one proves that a state that satisfied
/// it still does.
#[mode(spec), ext(spec_only, pure)]
fun is_valid_fee_state(self: &FeeState): bool {
    self.management_fee_bps() <= BPS_DENOMINATOR &&
    self.instant_redemption_fee_bps() <= BPS_DENOMINATOR &&
    self.performance_fee_rate() <= RATE_DENOMINATOR &&
    is_whole_or_empty(self.fee_collectors()) &&
    is_whole_or_empty(self.performance_fee_recipients())
}

/// Holds before every step of the loop in validate_collectors: the running total is the
/// shares read so far.
#[mode(spec), ext(spec_only(loop_inv(target = upshift_vault::fees::validate_collectors)), pure)]
fun validate_collectors_loop_inv(
    collectors: &vector<Collector>,
    total: u64,
    i: u64,
    stop: u64,
): bool {
    i <= stop && stop == collectors.length() &&
    total.to_int() == sum_map_range!<Collector, u64>(collectors, 0, i, |c| collector_pct(c))
}

/// A list of collectors is accepted only if it is not empty and its shares add up to 100%.
#[
    mode(spec),
    ext(
        spec(
            prove,
            ignore_abort,
            target = upshift_vault::fees::validate_collectors,
            interpreted = shares_total,
        ),
    ),
]
fun validate_collectors_spec(collectors: &vector<Collector>) {
    fees::validate_collectors(collectors);
    ensures(!collectors.is_empty() && shares_total(collectors) == RATE_DENOMINATOR.to_int());
}

/// A state built from validated parameters is valid.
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
    let state = params.new_state(initial_price, now_ms);
    ensures(is_valid_fee_state(&state));
    state
}

/// Setting the management rate aborts only above 100%.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::set_management_fee_bps))]
fun set_management_fee_bps_spec(state: &mut FeeState, value: u64) {
    let held = is_valid_fee_state(state);
    asserts(value <= BPS_DENOMINATOR);
    state.set_management_fee_bps(value);
    ensures(state.management_fee_bps() == value);
    ensures(!held || is_valid_fee_state(state));
}

/// Setting the performance rate aborts only above 100%, or above zero with no recipient.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::set_performance_fee_rate))]
fun set_performance_fee_rate_spec(state: &mut FeeState, value: u64): bool {
    let held = is_valid_fee_state(state);
    asserts(value <= RATE_DENOMINATOR);
    asserts(value == 0 || !state.performance_fee_recipients().is_empty());
    let changed = state.set_performance_fee_rate(value);
    ensures(state.performance_fee_rate() == value);
    ensures(!held || is_valid_fee_state(state));
    changed
}

/// Setting the instant-redemption rate aborts only above 100%.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::set_instant_redemption_fee_bps))]
fun set_instant_redemption_fee_bps_spec(state: &mut FeeState, value: u64): bool {
    let held = is_valid_fee_state(state);
    asserts(value <= BPS_DENOMINATOR);
    let changed = state.set_instant_redemption_fee_bps(value);
    ensures(state.instant_redemption_fee_bps() == value);
    ensures(!held || is_valid_fee_state(state));
    changed
}

/// A state that replaces its fee collectors stays valid.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::set_fee_collectors))]
fun set_fee_collectors_spec(state: &mut FeeState, value: vector<Collector>): bool {
    let held = is_valid_fee_state(state);
    let changed = state.set_fee_collectors(value);
    ensures(!held || is_valid_fee_state(state));
    changed
}

/// A state that replaces its performance-fee recipients stays valid.
#[
    mode(spec),
    ext(spec(prove, ignore_abort, target = upshift_vault::fees::set_performance_fee_recipients)),
]
fun set_performance_fee_recipients_spec(state: &mut FeeState, value: vector<Collector>): bool {
    let held = is_valid_fee_state(state);
    let changed = state.set_performance_fee_recipients(value);
    ensures(!held || is_valid_fee_state(state));
    changed
}

/// Resetting the watermark never aborts, sets it to the given value and leaves the time of the
/// last crystallization as it was.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::reset_high_watermark))]
fun reset_high_watermark_spec(state: &mut FeeState, par: u128) {
    let old_state = clone!(state);
    state.reset_high_watermark(par);
    ensures(state.high_watermark() == par);
    ensures(state.watermark_updated_ms() == old_state.watermark_updated_ms());
    ensures(!is_valid_fee_state(old_state) || is_valid_fee_state(state));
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

/// Holds before every step of the loop in total: the running total is the sum of the payouts
/// read so far.
#[mode(spec), ext(spec_only(loop_inv(target = upshift_vault::fees::total)), pure)]
fun total_loop_inv(payouts: &vector<u64>, total: u64, i: u64, stop: u64): bool {
    i <= stop && stop == payouts.length() && total.to_int() == sum_range(payouts, 0, i)
}

/// The total of a list of payouts is their sum.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::total))]
fun total_spec(payouts: &vector<u64>): u64 {
    let total = fees::total(payouts);
    ensures(total.to_int() == sum(payouts));
    total
}

// === The split of a fee ===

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
    (payouts[k] as u128) * (RATE_DENOMINATOR as u128) <= scaled_share(amount, &collectors[k])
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
/// collector's share. When the list is empty or its shares add up to 100%, the payouts add up
/// to at most the amount.
#[
    mode(spec),
    ext(
        spec(
            prove,
            ignore_abort,
            target = upshift_vault::fees::split_fee,
            interpreted = are_bounded_payouts,
        ),
    ),
]
fun split_fee_spec(amount: u64, collectors: &vector<Collector>): vector<u64> {
    let payouts = fees::split_fee(amount, collectors);
    ensures(payouts.length() == collectors.length());
    ensures(are_bounded_payouts(amount, collectors, &payouts));
    // The two lemmas carry the bound on each payout over to the total.
    scaled_shares_total(amount, collectors);
    bounded_payouts_total(amount, collectors, &payouts);
    ensures(!is_whole_or_empty(collectors) || sum(&payouts).lte(amount.to_int()));
    payouts
}

// === Lemmas for the total of a split ===
//
// Each lemma is a function that only counts through a vector, so that the prover can carry a
// claim along it one element at a time. Its spec states what holds at the end, and other
// specs call the function to use that.

/// The amount times a collector's share, before dividing by 1,000,000.
#[mode(spec), ext(spec_only, pure)]
fun scaled_share(amount: u64, collector: &Collector): u128 {
    (amount as u128) * (collector.pct() as u128)
}

/// Counts through the collectors.
#[mode(spec), ext(spec_only)]
fun scaled_shares_total(_amount: u64, collectors: &vector<Collector>) {
    let (count, mut read) = (collectors.length(), 0);
    while (read < count) {
        read = read + 1;
    };
}

/// Holds before every step: the scaled shares read so far are the amount times the shares
/// read so far. `_amount` is the lemma's parameter, unused in its body; the invariant has to
/// take it by the same name.
#[
    mode(spec),
    ext(
        spec_only(
            loop_inv(target = upshift_vault_specs::fees_and_vault_specs::scaled_shares_total),
        ),
        pure,
    ),
]
fun scaled_shares_total_loop_inv(
    _amount: u64,
    collectors: &vector<Collector>,
    count: u64,
    read: u64,
): bool {
    read <= count && count == collectors.length() &&
    sum_map_range!<Collector, u128>(collectors, 0, read, |c| scaled_share(_amount, c)) ==
    _amount
        .to_int()
        .mul(sum_map_range!<Collector, u64>(collectors, 0, read, |c| collector_pct(c)))
}

/// The scaled shares add up to the amount times the shares.
#[
    mode(spec),
    ext(
        spec(
            prove,
            target = upshift_vault_specs::fees_and_vault_specs::scaled_shares_total,
            interpreted = shares_total,
        ),
    ),
]
fun scaled_shares_total_spec(amount: u64, collectors: &vector<Collector>) {
    scaled_shares_total(amount, collectors);
    ensures(
        sum_map!<Collector, u128>(collectors, |c| scaled_share(amount, c)) ==
        amount.to_int().mul(shares_total(collectors)),
    );
}

/// Whether there is one payout for each collector, each within its bound.
#[mode(spec), ext(spec_only, pure, uninterpreted)]
fun are_bounded_payouts(
    amount: u64,
    collectors: &vector<Collector>,
    payouts: &vector<u64>,
): bool {
    payouts.length() == collectors.length() &&
    forall!<u64>(|k| is_bounded_payout(*k, amount, collectors, payouts))
}

/// Counts through the payouts, looking at the bound of each.
#[mode(spec), ext(spec_only)]
fun bounded_payouts_total(amount: u64, collectors: &vector<Collector>, payouts: &vector<u64>) {
    let (count, mut read) = (payouts.length(), 0);
    while (read < count) {
        let _within = is_bounded_payout(read, amount, collectors, payouts);
        read = read + 1;
    };
}

/// Holds before every step: when every payout is within its bound, the payouts read so far,
/// times 1,000,000, are at most the scaled shares read so far.
#[
    mode(spec),
    ext(
        spec_only(
            loop_inv(target = upshift_vault_specs::fees_and_vault_specs::bounded_payouts_total),
        ),
        pure,
    ),
]
fun bounded_payouts_total_loop_inv(
    amount: u64,
    collectors: &vector<Collector>,
    payouts: &vector<u64>,
    count: u64,
    read: u64,
): bool {
    read <= count && count == payouts.length() &&
    (
        !are_bounded_payouts(amount, collectors, payouts) ||
        sum_range(payouts, 0, read)
            .mul(RATE_DENOMINATOR.to_int())
            .lte(
                sum_map_range!<Collector, u128>(collectors, 0, read, |c| scaled_share(amount, c)),
            )
    )
}

/// Payouts that are each within their bound add up, times 1,000,000, to at most the scaled
/// shares.
#[
    mode(spec),
    ext(
        spec(
            prove,
            target = upshift_vault_specs::fees_and_vault_specs::bounded_payouts_total,
            interpreted = are_bounded_payouts,
        ),
    ),
]
fun bounded_payouts_total_spec(
    amount: u64,
    collectors: &vector<Collector>,
    payouts: &vector<u64>,
) {
    bounded_payouts_total(amount, collectors, payouts);
    ensures(
        !are_bounded_payouts(amount, collectors, payouts) ||
        sum(payouts)
            .mul(RATE_DENOMINATOR.to_int())
            .lte(sum_map!<Collector, u128>(collectors, |c| scaled_share(amount, c))),
    );
}

/// The split of a performance fee is the split of a fee: one payout for each recipient, at
/// most the amount in total when the list is empty or its shares add up to 100%.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::split_performance_fee))]
fun split_performance_fee_spec(amount: u64, recipients: &vector<Collector>): vector<u64> {
    let payouts = fees::split_performance_fee(amount, recipients);
    ensures(payouts.length() == recipients.length());
    ensures(!is_whole_or_empty(recipients) || sum(&payouts).lte(amount.to_int()));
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
    ensures(!is_valid_fee_state(old_state) || is_valid_fee_state(state));
    fee
}

// === The share price and the performance fee ===
//
// Each formula is written once, as a function, and every spec below states its claim through
// that function. The functions are marked uninterpreted: outside the specs that name them as
// interpreted, the prover knows only that two uses with the same arguments are the same
// value, and does not redo the arithmetic.

/// Assumed, not proven: `std::u128::pow` returns base^exponent and aborts only when that
/// does not fit u128. Its loop sits inside a standard-library macro, where no loop invariant
/// can be attached, so the prover would otherwise treat the result as arbitrary.
#[mode(spec), ext(spec(target = std::u128::pow))]
fun pow_spec(base: u128, exponent: u8): u128 {
    let power = base.to_int().pow(exponent.to_int());
    asserts(power.lte(std::u128::max_value!().to_int()));
    let result = std::u128::pow(base, exponent);
    ensures(result.to_int() == power);
    result
}

/// The price of one whole share: floor(10^decimals * A / S), and 10^decimals while no shares
/// are outstanding.
#[mode(spec), ext(spec_only, pure, uninterpreted)]
fun price_of(total_assets: u128, total_supply: u64, decimals: u8): Integer {
    let whole_share = 10u64.to_int().pow(decimals.to_int());
    if (total_supply == 0) whole_share
    else whole_share.mul(total_assets.to_int()).div(total_supply.to_int())
}

/// The performance fee. With W = floor(watermark * S / 10^decimals), the value of the supply
/// at the watermark: zero while A <= W, and floor((A - W) * rate / 1,000,000) above it.
#[mode(spec), ext(spec_only, pure, uninterpreted)]
fun fee_of(
    total_assets: u128,
    total_supply: u64,
    high_watermark: u128,
    decimals: u8,
    rate: u64,
): Integer {
    let assets = total_assets.to_int();
    let watermark_assets = high_watermark
        .to_int()
        .mul(total_supply.to_int())
        .div(10u64.to_int().pow(decimals.to_int()));
    if (assets.lte(watermark_assets)) 0u64.to_int()
    else assets.sub(watermark_assets).mul(rate.to_int()).div(RATE_DENOMINATOR.to_int())
}

/// A lemma: the performance fee is never negative.
#[mode(spec), ext(spec_only)]
fun fee_is_not_negative(
    _total_assets: u128,
    _total_supply: u64,
    _high_watermark: u128,
    _decimals: u8,
    _rate: u64,
) {}

#[
    mode(spec),
    ext(
        spec(
            prove,
            target = upshift_vault_specs::fees_and_vault_specs::fee_is_not_negative,
            interpreted = fee_of,
        ),
    ),
]
fun fee_is_not_negative_spec(
    total_assets: u128,
    total_supply: u64,
    high_watermark: u128,
    decimals: u8,
    rate: u64,
) {
    fee_is_not_negative(total_assets, total_supply, high_watermark, decimals, rate);
    ensures(
        fee_of(total_assets, total_supply, high_watermark, decimals, rate).gte(0u64.to_int()),
    );
}

/// The share price is `price_of`.
#[
    mode(spec),
    ext(
        spec(
            prove,
            ignore_abort,
            target = upshift_vault::share_math::share_price,
            interpreted = price_of,
        ),
    ),
]
fun share_price_spec(total_assets: u128, total_supply: u64, decimals: u8): u128 {
    let price = share_math::share_price(total_assets, total_supply, decimals);
    ensures(price.to_int() == price_of(total_assets, total_supply, decimals));
    price
}

/// The performance fee is `fee_of`.
#[
    mode(spec),
    ext(
        spec(
            prove,
            ignore_abort,
            target = upshift_vault::fees::performance_fee,
            interpreted = fee_of,
        ),
    ),
]
fun performance_fee_spec(
    total_assets: u128,
    total_supply: u64,
    high_watermark: u128,
    decimals: u8,
    rate: u64,
): u64 {
    let fee = fees::performance_fee(total_assets, total_supply, high_watermark, decimals, rate);
    ensures(fee.to_int() == fee_of(total_assets, total_supply, high_watermark, decimals, rate));
    fee
}

/// A successful crystallization returns the performance fee at the watermark and rate it
/// started from, leaves the watermark strictly higher, at the price of that moment, and
/// records the time. The rate and the recipients stay as they were.
#[
    mode(spec),
    ext(spec(prove, ignore_abort, target = upshift_vault::fees::crystallize_performance_fee)),
]
fun crystallize_performance_fee_spec(
    state: &mut FeeState,
    total_assets: u128,
    total_supply: u64,
    decimals: u8,
    now_ms: u64,
): u64 {
    let old_state = clone!(state);
    let fee = state.crystallize_performance_fee(total_assets, total_supply, decimals, now_ms);
    ensures(
        fee.to_int() ==
        fee_of(
            total_assets,
            total_supply,
            old_state.high_watermark(),
            decimals,
            old_state.performance_fee_rate(),
        ),
    );
    ensures(state.high_watermark() > old_state.high_watermark());
    ensures(state.high_watermark().to_int() == price_of(total_assets, total_supply, decimals));
    ensures(state.watermark_updated_ms() == now_ms);
    ensures(state.performance_fee_rate() == old_state.performance_fee_rate());
    ensures(state.performance_fee_recipients() == old_state.performance_fee_recipients());
    // Said of the total as well: the prover does not carry it over from the equal lists.
    ensures(
        shares_total(state.performance_fee_recipients()) ==
        shares_total(old_state.performance_fee_recipients()),
    );
    ensures(!is_valid_fee_state(old_state) || is_valid_fee_state(state));
    fee
}

/// What is due to the recipients is nothing unless the price is above the watermark, and at
/// most the performance fee.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::performance_fee_due))]
fun performance_fee_due_spec(
    state: &FeeState,
    total_assets: u128,
    total_supply: u64,
    decimals: u8,
): vector<u64> {
    let payouts = state.performance_fee_due(total_assets, total_supply, decimals);
    fee_is_not_negative(
        total_assets,
        total_supply,
        state.high_watermark(),
        decimals,
        state.performance_fee_rate(),
    );
    ensures(
        payouts.is_empty() ||
        price_of(total_assets, total_supply, decimals).gt(state.high_watermark().to_int()),
    );
    ensures(total_supply != 0 || payouts.is_empty());
    ensures(
        !is_whole_or_empty(state.performance_fee_recipients()) ||
        sum(&payouts)
            .lte(
                fee_of(
                    total_assets,
                    total_supply,
                    state.high_watermark(),
                    decimals,
                    state.performance_fee_rate(),
                ),
            ),
    );
    payouts
}

/// Settling pays nothing unless the price is above the watermark, and at most the performance
/// fee at the watermark and rate it started from when the recipients' list is empty or adds up
/// to 100%. It never lowers the watermark, with nothing to pay it leaves the state as it was,
/// and a valid state stays valid.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::settle_performance_fee))]
fun settle_performance_fee_spec(
    state: &mut FeeState,
    total_assets: u128,
    total_supply: u64,
    decimals: u8,
    now_ms: u64,
): vector<u64> {
    let old_state = clone!(state);
    let payouts = state.settle_performance_fee(total_assets, total_supply, decimals, now_ms);
    ensures(state.high_watermark() >= old_state.high_watermark());
    ensures(!payouts.is_empty() || state == old_state);
    ensures(total_supply != 0 || payouts.is_empty());
    ensures(
        payouts.is_empty() ||
        price_of(total_assets, total_supply, decimals).gt(old_state.high_watermark().to_int()),
    );
    ensures(
        !is_whole_or_empty(old_state.performance_fee_recipients()) ||
        sum(&payouts)
            .lte(
                fee_of(
                    total_assets,
                    total_supply,
                    old_state.high_watermark(),
                    decimals,
                    old_state.performance_fee_rate(),
                ),
            ),
    );
    ensures(!is_valid_fee_state(old_state) || is_valid_fee_state(state));
    payouts
}

// === The vault ledger ===

/// A deployment moves the amount from idle to deployed AUM and changes nothing else.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::operator_withdraw))]
fun operator_withdraw_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    auth: &Auth<Share, OperatorRole>,
    subaccount: address,
    amount: u64,
) {
    requires(vault.has_treasury_cap());
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    vault.operator_withdraw(registry, auth, subaccount, amount);
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets().to_int() == old_idle.to_int().sub(amount.to_int()));
    ensures(vault.deployed_aum().to_int() == old_deployed.to_int().add(amount.to_int()));
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// A return moves the amount from deployed AUM to idle and changes nothing else.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::operator_deposit))]
fun operator_deposit_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    auth: &Auth<Share, OperatorRole>,
) {
    requires(vault.has_treasury_cap());
    let amount = payment.value();
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    vault.operator_deposit(registry, payment, auth);
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets().to_int() == old_idle.to_int().add(amount.to_int()));
    ensures(vault.deployed_aum().to_int() == old_deployed.to_int().sub(amount.to_int()));
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// A report sets deployed AUM to the reported value and changes nothing else.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::operator_update_aum))]
fun operator_update_aum_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    auth: &Auth<Share, OperatorRole>,
    new_deployed_aum: u64,
    clock: &Clock,
) {
    requires(vault.has_treasury_cap());
    let (old_idle, old_supply) = (vault.idle_assets(), vault.total_supply());
    let old_fees = vault.total_collectable_fees();
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    vault.operator_update_aum(registry, auth, new_deployed_aum, clock);
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets() == old_idle);
    ensures(vault.deployed_aum() == new_deployed_aum);
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// A deposit raises idle by the payment less the performance fee it settles, which is at most
/// the NAV before the deposit. It raises the supply by the shares it returns and changes
/// nothing else. With no shares outstanding it mints at par; otherwise it mints
/// floor(assets * supply / NAV after the fee), so the price after the fee does not fall for
/// the holders already in.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::deposit))]
fun deposit_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Balance<Asset>,
    payer: address,
    receiver: address,
    min_shares_out: u64,
    clock: &Clock,
): Balance<Share> {
    requires(vault.has_treasury_cap());
    let assets = payment.value();
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let old_nav = old_idle.to_int().add(old_deployed.to_int()).sub(old_fees.to_int());
    let nav = share_math::total_assets(old_idle, old_deployed, old_fees);
    let (old_watermark, old_rate) = (
        vault.fee_state().high_watermark(),
        vault.fee_state().performance_fee_rate(),
    );
    let whole = is_whole_or_empty(vault.fee_state().performance_fee_recipients());
    let decimals = vault.decimals();
    let minted = vault.deposit(registry, payment, payer, receiver, min_shares_out, clock);
    let fee_paid = old_idle.to_int().add(assets.to_int()).sub(vault.idle_assets().to_int());
    ensures(vault.has_treasury_cap());
    ensures(fee_paid.gte(0u64.to_int()));
    // A NAV below zero counts as zero.
    ensures(fee_paid == 0u64.to_int() || fee_paid.lte(old_nav));
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply().to_int() == old_supply.to_int().add(minted.value().to_int()));
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
    // The fee settled: none with no shares outstanding, and at most the performance fee when
    // the recipients' shares add up to 100%.
    ensures(old_supply != 0 || fee_paid == 0u64.to_int());
    ensures(
        old_supply == 0 || !whole ||
        fee_paid.lte(fee_of(nav, old_supply, old_watermark, decimals, old_rate)),
    );
    ensures(old_supply != 0 || minted.value() == assets);
    // With shares outstanding, the shares minted are floor(assets * supply / NAV after the fee).
    ensures(
        old_supply == 0 ||
        minted.value().to_int() ==
        assets.to_int().mul(old_supply.to_int()).div(old_nav.sub(fee_paid)),
    );
    // So the price, taken after the settled fee, does not fall for the holders already in.
    let new_nav = vault
        .idle_assets()
        .to_int()
        .add(vault.deployed_aum().to_int())
        .sub(vault.total_collectable_fees().to_int());
    let (priced_at, supply) = (old_nav.sub(fee_paid), vault.total_supply().to_int());
    exact_mint_keeps_price(
        assets.to_int(),
        old_supply.to_int(),
        priced_at,
        minted.value().to_int(),
        new_nav,
        supply,
    );
    ensures(old_supply == 0 || new_nav.mul(old_supply.to_int()).gte(priced_at.mul(supply)));
    minted
}

/// A redemption lowers idle by the assets it returns and the supply by the shares burned.
/// The fee pool does not decrease, and nothing else changes. What leaves the NAV, the payout
/// plus the fee, is floor(burned * NAV / supply), so the price does not fall for the holders
/// who stay: NAV after * supply before >= NAV before * supply after.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::redeem))]
fun redeem_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Balance<Share>,
    holder: address,
    recipient: address,
    min_assets_out: u64,
): Balance<Asset> {
    requires(vault.has_treasury_cap());
    let burned = shares.value();
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let old_nav = old_idle.to_int().add(old_deployed.to_int()).sub(old_fees.to_int());
    let payout = vault.redeem(registry, shares, holder, recipient, min_assets_out);
    let nav = vault
        .idle_assets()
        .to_int()
        .add(vault.deployed_aum().to_int())
        .sub(vault.total_collectable_fees().to_int());
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets().to_int() == old_idle.to_int().sub(payout.value().to_int()));
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply().to_int() == old_supply.to_int().sub(burned.to_int()));
    ensures(vault.total_collectable_fees() >= old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
    // What left the NAV, the payout plus the fee, is floor(burned * NAV / supply).
    let (gross, supply) = (old_nav.sub(nav), vault.total_supply().to_int());
    ensures(gross == burned.to_int().mul(old_nav).div(old_supply.to_int()));
    // So the price does not fall for the holders who stay.
    exact_burn_keeps_price(burned.to_int(), old_supply.to_int(), old_nav, gross, nav, supply);
    ensures(nav.mul(old_supply.to_int()).gte(old_nav.mul(supply)));
    payout
}

/// Finalizing a request lowers the supply and the pending shares by the request's shares and
/// the pending requests by one, and changes nothing else. What leaves idle is
/// floor(burned * NAV / supply), so the price does not fall for the holders who stay.
#[
    mode(spec),
    ext(spec(prove, ignore_abort, target = upshift_vault::vault::finalize_withdrawal_checked)),
]
fun finalize_withdrawal_checked_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    min_assets_out: u64,
    clock: &Clock,
    ctx: &TxContext,
) {
    requires(vault.has_treasury_cap());
    let burned = request.shares();
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let old_nav = old_idle.to_int().add(old_deployed.to_int()).sub(old_fees.to_int());
    vault.finalize_withdrawal_checked(registry, request, min_assets_out, clock, ctx);
    let nav = vault
        .idle_assets()
        .to_int()
        .add(vault.deployed_aum().to_int())
        .sub(vault.total_collectable_fees().to_int());
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets() <= old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply().to_int() == old_supply.to_int().sub(burned.to_int()));
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests().to_int() == old_requests.to_int().sub(1u64.to_int()));
    ensures(vault.pending_shares().to_int() == old_shares.to_int().sub(burned.to_int()));
    // What left idle is floor(burned * NAV / supply).
    let paid = old_idle.to_int().sub(vault.idle_assets().to_int());
    let supply = vault.total_supply().to_int();
    ensures(paid == burned.to_int().mul(old_nav).div(old_supply.to_int()));
    // So the price does not fall for the holders who stay.
    exact_burn_keeps_price(burned.to_int(), old_supply.to_int(), old_nav, paid, nav, supply);
    ensures(nav.mul(old_supply.to_int()).gte(old_nav.mul(supply)));
}

/// Counting a new request raises the pending requests by one and the pending shares by the
/// shares escrowed, and changes nothing else. request_withdrawal changes the ledger through
/// this step alone. It has no spec of its own: it claims a derived ID on the vault's UID, and
/// the prover rejects every function that does.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::open_request))]
fun open_request_spec<Asset, Share>(vault: &mut Vault<Asset, Share>, shares: u64) {
    requires(vault.has_treasury_cap());
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    vault.open_request(shares);
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets() == old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests().to_int() == old_requests.to_int().add(1u64.to_int()));
    ensures(vault.pending_shares().to_int() == old_shares.to_int().add(shares.to_int()));
}

/// Cancelling a request returns exactly its shares, lowers the pending shares by them and the
/// pending requests by one, and changes nothing else.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::cancel_withdrawal))]
fun cancel_withdrawal_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    sender: address,
): Balance<Share> {
    requires(vault.has_treasury_cap());
    let escrowed = request.shares();
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let returned = vault.cancel_withdrawal(registry, request, sender);
    ensures(vault.has_treasury_cap());
    ensures(returned.value() == escrowed);
    ensures(vault.idle_assets() == old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests().to_int() == old_requests.to_int().sub(1u64.to_int()));
    ensures(vault.pending_shares().to_int() == old_shares.to_int().sub(returned.value().to_int()));
    returned
}

/// Charging the management fee raises the fee pool by at most the NAV before the charge and
/// changes nothing else.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::charge_management_fee))]
fun charge_management_fee_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    clock: &Clock,
) {
    requires(vault.has_treasury_cap());
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let old_nav = old_idle.to_int().add(old_deployed.to_int()).sub(old_fees.to_int());
    vault.charge_management_fee(registry, clock);
    let charged = vault.total_collectable_fees().to_int().sub(old_fees.to_int());
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets() == old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(charged.gte(0u64.to_int()));
    // A NAV below zero counts as zero.
    ensures(charged == 0u64.to_int() || charged.lte(old_nav));
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// Accruing the management fee raises the fee pool by at most the NAV before it and changes
/// nothing else. This helper is all that charge_management_fee and
/// execute_management_fee_change do to the ledger. The second has no spec of its own: it
/// takes the scheduled rate out of a dynamic field on the vault, which the prover rejects.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::accrue_management_fee))]
fun vault_accrue_management_fee_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    clock: &Clock,
) {
    requires(vault.has_treasury_cap());
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let old_nav = old_idle.to_int().add(old_deployed.to_int()).sub(old_fees.to_int());
    vault.accrue_management_fee(clock);
    let charged = vault.total_collectable_fees().to_int().sub(old_fees.to_int());
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets() == old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(charged.gte(0u64.to_int()));
    // A NAV below zero counts as zero.
    ensures(charged == 0u64.to_int() || charged.lte(old_nav));
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// Collecting fees lowers idle and the fee pool by the same amount, so the NAV is unchanged,
/// and changes nothing else.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::collect_fees))]
fun collect_fees_spec<Asset, Share>(vault: &mut Vault<Asset, Share>, registry: &Registry) {
    requires(vault.has_treasury_cap());
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let old_nav = old_idle.to_int().add(old_deployed.to_int()).sub(old_fees.to_int());
    vault.collect_fees(registry);
    let paid = old_fees.to_int().sub(vault.total_collectable_fees().to_int());
    let nav = vault
        .idle_assets()
        .to_int()
        .add(vault.deployed_aum().to_int())
        .sub(vault.total_collectable_fees().to_int());
    ensures(vault.has_treasury_cap());
    ensures(paid.gte(0u64.to_int()));
    ensures(vault.idle_assets().to_int() == old_idle.to_int().sub(paid));
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(nav == old_nav);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// Charging performance fees does not increase idle and changes nothing else in the ledger.
#[
    mode(spec),
    ext(spec(prove, ignore_abort, target = upshift_vault::vault::charge_performance_fees)),
]
fun charge_performance_fees_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    clock: &Clock,
) {
    requires(vault.has_treasury_cap());
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    let nav = share_math::total_assets(old_idle, old_deployed, old_fees);
    let (old_watermark, old_rate) = (
        vault.fee_state().high_watermark(),
        vault.fee_state().performance_fee_rate(),
    );
    let whole = is_whole_or_empty(vault.fee_state().performance_fee_recipients());
    let decimals = vault.decimals();
    vault.charge_performance_fees(registry, clock);
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets() <= old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
    // When the recipients' shares add up to 100%, what leaves idle is at most the fee.
    ensures(
        !whole ||
        old_idle
            .to_int()
            .sub(vault.idle_assets().to_int())
            .lte(fee_of(nav, old_supply, old_watermark, decimals, old_rate)),
    );
}

/// Paying out of idle lowers idle by the total of the payouts, so idle does not increase, and
/// changes nothing else in the ledger.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::vault::pay_from_idle))]
fun pay_from_idle_spec<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    recipients: vector<Collector>,
    payouts: vector<u64>,
) {
    requires(vault.has_treasury_cap());
    let total = sum(&payouts);
    let (old_idle, old_deployed) = (vault.idle_assets(), vault.deployed_aum());
    let (old_supply, old_fees) = (vault.total_supply(), vault.total_collectable_fees());
    let (old_requests, old_shares) = (vault.pending_requests(), vault.pending_shares());
    vault.pay_from_idle(recipients, payouts);
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets().to_int() == old_idle.to_int().sub(total));
    ensures(vault.idle_assets() <= old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// Holds before every payout of pay_from_idle: the first `i` payouts have left idle, and the
/// rest wait in `v2`, last first.
#[mode(spec), ext(spec_only(loop_inv(target = upshift_vault::vault::pay_from_idle)), pure)]
fun pay_from_idle_loop_inv<Asset, Share>(
    vault: &Vault<Asset, Share>,
    __old_vault: &Vault<Asset, Share>,
    payouts: &vector<u64>,
    v2: &vector<u64>,
    i: u64,
    stop: u64,
): bool {
    i <= stop && stop == payouts.length() && v2.length() == stop - i &&
    forall!<u64>(|k| is_reversed_rest(*k, v2, payouts)) &&
    vault.has_treasury_cap() && __old_vault.has_treasury_cap() &&
    vault.idle_assets().to_int() ==
    __old_vault.idle_assets().to_int().sub(sum_range(payouts, 0, i)) &&
    vault.idle_assets() <= __old_vault.idle_assets() &&
    vault.deployed_aum() == __old_vault.deployed_aum() &&
    vault.total_supply() == __old_vault.total_supply() &&
    vault.total_collectable_fees() == __old_vault.total_collectable_fees() &&
    vault.pending_requests() == __old_vault.pending_requests() &&
    vault.pending_shares() == __old_vault.pending_shares()
}

/// Whether `rest[k]`, when there is one, is the element of `all` at the same distance from the
/// end: `rest` is then the unread part of `all`, reversed.
#[mode(spec), ext(spec_only, pure)]
fun is_reversed_rest(k: u64, rest: &vector<u64>, all: &vector<u64>): bool {
    k >= rest.length() || rest.length() > all.length() || rest[k] == all[all.length() - 1 - k]
}

/// A lemma, stated as a function with nothing in it so that specs can call it: minting
/// floor(assets * supply / NAV) shares for the assets does not lower the price.
#[mode(spec), ext(spec_only)]
fun exact_mint_keeps_price(
    _assets: Integer,
    _old_supply: Integer,
    _priced_at: Integer,
    _minted: Integer,
    _nav: Integer,
    _supply: Integer,
) {}

/// (NAV + assets) * supply before >= NAV * (supply before + minted), when the shares minted
/// are floor(assets * supply before / NAV). Stated as an implication, so that calling the
/// lemma asks nothing of the caller.
#[
    mode(spec),
    ext(spec(prove, target = upshift_vault_specs::fees_and_vault_specs::exact_mint_keeps_price)),
]
fun exact_mint_keeps_price_spec(
    assets: Integer,
    old_supply: Integer,
    priced_at: Integer,
    minted: Integer,
    nav: Integer,
    supply: Integer,
) {
    let zero = 0u64.to_int();
    exact_mint_keeps_price(assets, old_supply, priced_at, minted, nav, supply);
    ensures(
        !(
            assets.gte(zero) && old_supply.gt(zero) && priced_at.gt(zero) &&
            minted == assets.mul(old_supply).div(priced_at) &&
            nav == priced_at.add(assets) &&
            supply == old_supply.add(minted)
        ) ||
        nav.mul(old_supply).gte(priced_at.mul(supply)),
    );
}

/// The same for a redemption: taking floor(burned * NAV / supply) out of the NAV for the
/// shares burned does not lower the price.
#[mode(spec), ext(spec_only)]
fun exact_burn_keeps_price(
    _burned: Integer,
    _old_supply: Integer,
    _old_nav: Integer,
    _paid: Integer,
    _nav: Integer,
    _supply: Integer,
) {}

/// (NAV - paid) * supply before >= NAV * (supply before - burned), when what is paid is
/// floor(burned * NAV / supply before).
#[
    mode(spec),
    ext(spec(prove, target = upshift_vault_specs::fees_and_vault_specs::exact_burn_keeps_price)),
]
fun exact_burn_keeps_price_spec(
    burned: Integer,
    old_supply: Integer,
    old_nav: Integer,
    paid: Integer,
    nav: Integer,
    supply: Integer,
) {
    exact_burn_keeps_price(burned, old_supply, old_nav, paid, nav, supply);
    ensures(
        !(
            old_supply.gt(0u64.to_int()) &&
            paid == burned.mul(old_nav).div(old_supply) &&
            nav == old_nav.sub(paid) &&
            supply == old_supply.sub(burned)
        ) ||
        nav.mul(old_supply).gte(old_nav.mul(supply)),
    );
}
