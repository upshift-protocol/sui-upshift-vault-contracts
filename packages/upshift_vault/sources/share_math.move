/// Defines pure NAV, share conversion and pricing interfaces.
/// Uses virtual offsets and vault-favoring rounding.
///
/// With A = total assets, S = total supply and k = the vault's share offset:
///   minted shares = floor(max(a * (S + k) / (A + k), a * S / A))
///   gross assets  = floor(min(s * (A + k) / (S + k), s * A / S))
/// Above par the offset term binds; below par the pro-rata term binds.
/// A pro-rata term with a zero divisor is left out: minting into an empty
/// ledger (A == 0) and pricing with no shares outstanding (S == 0).
/// A == 0 with S > 0 has no price and aborts.
///
/// Intermediate values use u128 and abort on overflow; no value is truncated silently.
/// The offset must be nonzero. Callers supply the vault's own offset, which the vault
/// validates at creation.
module upshift_vault::share_math;

/// Largest exponent for which 10^decimals fits u128.
const MAX_DECIMALS: u8 = 38;

#[error(code = 0)]
const ESharePriceUndefined: vector<u8> =
    b"Share price is undefined with zero assets and outstanding shares";
#[error(code = 1)]
const EArithmeticOverflow: vector<u8> = b"Intermediate value does not fit u128";
#[error(code = 2)]
const EOutputOverflow: vector<u8> = b"Conversion result does not fit u64";
#[error(code = 3)]
const EZeroShareOffset: vector<u8> = b"Share offset must be nonzero";

/// Return max(0, idle + deployed AUM - collectable fees) in asset base units.
public fun total_assets(idle: u64, deployed_aum: u64, collectable_fees: u64): u128 {
    let gross = (idle as u128) + (deployed_aum as u128);
    gross.saturating_sub(collectable_fees as u128)
}

/// Return the rounded-down maximum of virtual-offset and pro-rata share conversions.
/// Aborts for a zero offset, undefined zero-NAV conversion or arithmetic/output overflow.
public fun shares_for_deposit(
    assets: u64,
    total_supply: u64,
    total_assets: u128,
    share_offset: u64,
): u64 {
    assert!(share_offset > 0, EZeroShareOffset);
    assert!(total_assets > 0 || total_supply == 0, ESharePriceUndefined);
    let assets = assets as u128;
    let supply = total_supply as u128;
    let offset = share_offset as u128;
    let with_offset = mul_div(assets, supply + offset, add(total_assets, offset));
    let shares = if (total_assets == 0) {
        with_offset
    } else {
        with_offset.max(mul_div(assets, supply, total_assets))
    };
    narrow(shares)
}

/// Return the rounded-down minimum of virtual-offset and pro-rata asset conversions.
/// Aborts for a zero offset, undefined zero-NAV conversion or arithmetic/output overflow.
public fun assets_for_redemption(
    shares: u64,
    total_supply: u64,
    total_assets: u128,
    share_offset: u64,
): u64 {
    narrow(redemption_value(shares as u128, total_supply, total_assets, share_offset))
}

/// Return the current price in asset base units per 10^decimals shares.
/// The price is what one whole share redeems for, before narrowing to u64.
/// Aborts for a zero offset, zero NAV with outstanding shares, decimals above 38 or
/// intermediate arithmetic overflow.
public fun share_price(
    total_assets: u128,
    total_supply: u64,
    share_offset: u64,
    decimals: u8,
): u128 {
    assert!(decimals <= MAX_DECIMALS, EArithmeticOverflow);
    redemption_value(10u128.pow(decimals), total_supply, total_assets, share_offset)
}

/// Value `shares` at the lower of the offset and pro-rata conversions.
fun redemption_value(shares: u128, total_supply: u64, total_assets: u128, share_offset: u64): u128 {
    assert!(share_offset > 0, EZeroShareOffset);
    assert!(total_assets > 0 || total_supply == 0, ESharePriceUndefined);
    let supply = total_supply as u128;
    let offset = share_offset as u128;
    let with_offset = mul_div(shares, add(total_assets, offset), supply + offset);
    if (supply == 0) {
        with_offset
    } else {
        with_offset.min(mul_div(shares, total_assets, supply))
    }
}

/// Return floor(x * y / z) using a u128 product; z must be nonzero.
fun mul_div(x: u128, y: u128, z: u128): u128 {
    x.checked_mul(y).destroy_or!(abort EArithmeticOverflow) / z
}

fun add(x: u128, y: u128): u128 {
    x.checked_add(y).destroy_or!(abort EArithmeticOverflow)
}

fun narrow(value: u128): u64 {
    value.try_as_u64().destroy_or!(abort EOutputOverflow)
}
