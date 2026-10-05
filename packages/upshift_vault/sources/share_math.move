/// Defines pure NAV, share conversion and pricing interfaces.
/// Uses virtual offsets and vault-favoring rounding.

module upshift_vault::share_math;

/// Return max(0, idle + deployed AUM - collectable fees) in asset base units.
public fun total_assets(_idle: u64, _deployed_aum: u64, _collectable_fees: u64): u128 {
    abort
}

/// Return the rounded-down maximum of virtual-offset and pro-rata share conversions.
/// Aborts for undefined zero-NAV conversion or arithmetic/output overflow.
public fun shares_for_deposit(
    _assets: u64,
    _total_supply: u64,
    _total_assets: u128,
    _share_offset: u64,
): u64 {
    abort
}

/// Return the rounded-down minimum of virtual-offset and pro-rata asset conversions.
/// Aborts for undefined zero-NAV conversion or arithmetic/output overflow.
public fun assets_for_redemption(
    _shares: u64,
    _total_supply: u64,
    _total_assets: u128,
    _share_offset: u64,
): u64 {
    abort
}

/// Return the current price in asset base units per 10^decimals shares.
/// Aborts for zero NAV with outstanding shares or intermediate arithmetic overflow.
public fun share_price(
    _total_assets: u128,
    _total_supply: u64,
    _share_offset: u64,
    _decimals: u8,
): u128 {
    abort
}
