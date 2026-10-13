/// The share price and the performance fee measured against the high watermark.
///
/// Everything here depends on 10^decimals, and so on one assumption about the standard
/// library: `pow_spec` below is taken as given, not proven. The prover applies such a summary
/// only to the specs of the module that declares it, which is why these specs live together.
/// Abort conditions are not specified: they run through the same power.
module upshift_vault_specs::watermark_specs;

use upshift_vault::{fees::{Self, FeeState}, share_math};

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, clone, ensures};

#[mode(spec), ext(spec_only)]
const RATE_DENOMINATOR: u64 = 1_000_000;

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

/// The price of one whole share is floor(10^decimals * A / S), and 10^decimals while no
/// shares are outstanding.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::share_math::share_price))]
fun share_price_spec(total_assets: u128, total_supply: u64, decimals: u8): u128 {
    let whole_share = 10u64.to_int().pow(decimals.to_int());
    let price = share_math::share_price(total_assets, total_supply, decimals);
    ensures(total_supply != 0 || price.to_int() == whole_share);
    ensures(
        total_supply == 0 ||
        price.to_int() == whole_share.mul(total_assets.to_int()).div(total_supply.to_int()),
    );
    price
}

/// With W = floor(watermark * S / 10^decimals), the value of the supply at the watermark:
/// the performance fee is zero while A <= W, and floor((A - W) * rate / 1,000,000) above it,
/// which at a rate of at most 100% is at most the gain A - W.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::fees::performance_fee))]
fun performance_fee_spec(
    total_assets: u128,
    total_supply: u64,
    high_watermark: u128,
    decimals: u8,
    rate: u64,
): u64 {
    let assets = total_assets.to_int();
    let watermark_assets = high_watermark
        .to_int()
        .mul(total_supply.to_int())
        .div(10u64.to_int().pow(decimals.to_int()));
    let gain = assets.sub(watermark_assets);
    let fee = fees::performance_fee(total_assets, total_supply, high_watermark, decimals, rate);
    ensures(assets.gt(watermark_assets) || fee == 0);
    ensures(
        assets.lte(watermark_assets) ||
        fee.to_int() == gain.mul(rate.to_int()).div(RATE_DENOMINATOR.to_int()),
    );
    ensures(assets.lte(watermark_assets) || rate > RATE_DENOMINATOR || fee.to_int().lte(gain));
    fee
}

/// A successful crystallization leaves the watermark strictly higher than before, at the
/// price of that moment, and records the time.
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
    ensures(state.high_watermark() > old_state.high_watermark());
    ensures(state.watermark_updated_ms() == now_ms);
    ensures(
        state.high_watermark().to_int() ==
        10u64
            .to_int()
            .pow(decimals.to_int())
            .mul(total_assets.to_int())
            .div(total_supply.to_int()),
    );
    fee
}

/// Settling never lowers the watermark, and with nothing to pay it leaves the state as it was.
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
    payouts
}
