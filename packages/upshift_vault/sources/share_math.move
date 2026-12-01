// SPDX-License-Identifier: BUSL-1.1

/// Defines pure NAV, share conversion and pricing interfaces.
/// Prices shares pro-rata and rounds in the vault's favor.
///
/// With A = total assets and S = total supply:
///   minted shares = floor(a * S / A)
///   gross assets  = floor(s * A / S)
/// With no shares outstanding (S == 0) both conversions are at par: one share per asset unit.
/// A == 0 with S > 0 has no price and aborts.
///
/// Intermediate values use u128 and abort on overflow; no value is truncated silently.
module upshift_vault::share_math;

/// Largest share decimals. A whole share is 10^decimals units and the price multiplies that
/// by total assets, so beyond 18 the product leaves u128 at ordinary sizes.
const MAX_DECIMALS: u8 = 18;

#[error(code = 0)]
const ESharePriceUndefined: vector<u8> =
    b"Share price is undefined with zero assets and outstanding shares";
#[error(code = 1)]
const EArithmeticOverflow: vector<u8> = b"Intermediate value does not fit u128";
#[error(code = 2)]
const EOutputOverflow: vector<u8> = b"Conversion result does not fit u64";

/// Return max(0, idle + deployed AUM - collectable fees) in asset base units.
public(package) fun total_assets(idle: u64, deployed_aum: u64, collectable_fees: u64): u128 {
    let gross = (idle as u128) + (deployed_aum as u128);
    gross.saturating_sub(collectable_fees as u128)
}

/// Return the rounded-down pro-rata share conversion; par with no shares outstanding.
/// Aborts for an undefined zero-NAV conversion or an output above u64.
public(package) fun shares_for_deposit(assets: u64, total_supply: u64, total_assets: u128): u64 {
    assert!(total_assets > 0 || total_supply == 0, ESharePriceUndefined);
    if (total_supply == 0) return assets;
    narrow(mul_div(assets as u128, total_supply as u128, total_assets))
}

/// Return the rounded-down pro-rata asset conversion; par with no shares outstanding.
/// Aborts for an undefined zero-NAV conversion or arithmetic/output overflow.
public(package) fun assets_for_redemption(shares: u64, total_supply: u64, total_assets: u128): u64 {
    narrow(redemption_value(shares as u128, total_supply, total_assets))
}

/// Return the current price in asset base units per 10^decimals shares.
/// The price is what one whole share redeems for, before narrowing to u64.
/// Aborts for zero NAV with outstanding shares, decimals above 18 or
/// intermediate arithmetic overflow.
public(package) fun share_price(total_assets: u128, total_supply: u64, decimals: u8): u128 {
    assert!(decimals <= MAX_DECIMALS, EArithmeticOverflow);
    redemption_value(10u128.pow(decimals), total_supply, total_assets)
}

/// share_price rounded up; equal to it at par and whenever the division is exact.
/// Aborts like share_price.
public(package) fun share_price_rounded_up(
    total_assets: u128,
    total_supply: u64,
    decimals: u8,
): u128 {
    assert!(decimals <= MAX_DECIMALS, EArithmeticOverflow);
    assert!(total_assets > 0 || total_supply == 0, ESharePriceUndefined);
    let whole_share = 10u128.pow(decimals);
    if (total_supply == 0) return whole_share;
    whole_share
        .checked_mul(total_assets)
        .destroy_or!(abort EArithmeticOverflow)
        .div_ceil(total_supply as u128)
}

/// Value `shares` pro-rata; at par with no shares outstanding.
fun redemption_value(shares: u128, total_supply: u64, total_assets: u128): u128 {
    assert!(total_assets > 0 || total_supply == 0, ESharePriceUndefined);
    if (total_supply == 0) return shares;
    mul_div(shares, total_assets, total_supply as u128)
}

/// Return floor(x * y / z) using a u128 product; z must be nonzero.
fun mul_div(x: u128, y: u128, z: u128): u128 {
    x.checked_mul(y).destroy_or!(abort EArithmeticOverflow) / z
}

fun narrow(value: u128): u64 {
    value.try_as_u64().destroy_or!(abort EOutputOverflow)
}
