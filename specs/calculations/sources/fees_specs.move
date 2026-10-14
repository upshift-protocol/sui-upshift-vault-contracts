/// Proves the fee calculations: the instant-redemption and management fees, the split of a
/// fee among its collectors, the performance fee and the watermark, and what every fee state
/// satisfies: no rate above 100%, and collector shares that add up to 100%.
///
/// The specs of functions that call each other are in this one module on purpose: the prover
/// uses the proven spec of a function that has a loop only inside the module that declares
/// it, and an assumed spec likewise. One spec here is assumed, not proven: `pow_spec`, about
/// the standard library. The share price and everything about the performance fee rely on it.
module upshift_vault_specs::fees_specs;

use std::integer::Integer;
use upshift_vault::{fees::{Self, Collector, FeeState}, share_math};

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, clone, ensures, forall};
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

/// Rates never exceed 100%: 10,000 basis points for the management and instant-redemption
/// fees, 1,000,000 millionths for the performance fee. Each list of collectors is empty or
/// has shares that add up to 100%.
/// The prover assumes this of every FeeState a spec receives and checks it of every FeeState
/// a spec returns or holds by `&mut`. The specs below cover every function of `fees` that
/// returns or mutates a FeeState, so no path can break it.
/// Marked pure because pure helpers over a type that holds a FeeState call it.
#[mode(spec), ext(spec_only(inv_target = upshift_vault::fees::FeeState), pure)]
public fun fee_state_inv(self: &FeeState): bool {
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

/// Resetting the watermark never aborts, sets it to the given value and leaves the time of the
/// last crystallization as it was.
#[mode(spec), ext(spec(prove, target = upshift_vault::fees::reset_high_watermark))]
fun reset_high_watermark_spec(state: &mut FeeState, par: u128) {
    let old_state = clone!(state);
    state.reset_high_watermark(par);
    ensures(state.high_watermark() == par);
    ensures(state.watermark_updated_ms() == old_state.watermark_updated_ms());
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
/// read so far.
#[
    mode(spec),
    ext(
        spec_only(
            loop_inv(target = upshift_vault_specs::fees_specs::scaled_shares_total),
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
            target = upshift_vault_specs::fees_specs::scaled_shares_total,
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
            loop_inv(target = upshift_vault_specs::fees_specs::bounded_payouts_total),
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
            target = upshift_vault_specs::fees_specs::bounded_payouts_total,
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
            target = upshift_vault_specs::fees_specs::fee_is_not_negative,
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
    fee
}

/// What is due to the recipients is nothing unless shares are outstanding and the price is
/// above the watermark, and at most the performance fee.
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

/// Settling never lowers the watermark, and with nothing to pay it leaves the state as it was.
/// It pays at most the performance fee at the watermark and rate it started from.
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
    payouts
}
