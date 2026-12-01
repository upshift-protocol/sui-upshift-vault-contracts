// SPDX-License-Identifier: BUSL-1.1

/// Proves the rounding, bounds and abort conditions of the share conversions.
///
/// With A = total assets, S = total supply, a = assets paid in and s = shares given back.
module upshift_vault_specs::share_math_specs;

use upshift_vault::share_math;

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, ensures, requires};

/// NAV is idle plus deployed capital less the collectable fees, floored at zero; it never aborts.
#[mode(spec), ext(spec(prove, target = upshift_vault::share_math::total_assets))]
fun total_assets_spec(idle: u64, deployed_aum: u64, collectable_fees: u64): u128 {
    let nav = share_math::total_assets(idle, deployed_aum, collectable_fees);
    let (gross, fees) = (idle.to_int().add(deployed_aum.to_int()), collectable_fees.to_int());
    ensures(gross.lt(fees) || nav.to_int() == gross.sub(fees));
    ensures(gross.gte(fees) || nav == 0);
    nav
}

/// A deposit mints floor(a * S / A) shares, and a at par while no shares are outstanding.
/// It aborts only for a price that is undefined (A = 0 with S > 0) or a result above u64.
#[mode(spec), ext(spec(prove, target = upshift_vault::share_math::shares_for_deposit))]
fun shares_for_deposit_spec(assets: u64, total_supply: u64, total_assets: u128): u64 {
    asserts(total_assets > 0 || total_supply == 0);
    if (total_supply != 0) {
        asserts(
            assets
                .to_int()
                .mul(total_supply.to_int())
                .div(total_assets.to_int())
                .lte(std::u64::max_value!().to_int()),
        );
    };
    let shares = share_math::shares_for_deposit(assets, total_supply, total_assets);
    let (paid, minted) = (assets.to_int().mul(total_supply.to_int()), shares.to_int());
    ensures(total_supply != 0 || shares == assets);
    ensures(total_supply == 0 || minted == paid.div(total_assets.to_int()));
    ensures(total_supply == 0 || minted.mul(total_assets.to_int()).lte(paid));
    ensures(
        total_supply == 0 ||
        paid.lt(minted.add(1u64.to_int()).mul(total_assets.to_int())),
    );
    shares
}

/// A redemption pays floor(s * A / S) assets, and s at par while no shares are outstanding.
/// It aborts only for an undefined price, a product above u128 or a result above u64.
/// Redeeming the whole supply pays exactly A.
#[mode(spec), ext(spec(prove, target = upshift_vault::share_math::assets_for_redemption))]
fun assets_for_redemption_spec(shares: u64, total_supply: u64, total_assets: u128): u64 {
    asserts(total_assets > 0 || total_supply == 0);
    if (total_supply != 0) {
        let product = shares.to_int().mul(total_assets.to_int());
        asserts(product.lte(std::u128::max_value!().to_int()));
        asserts(product.div(total_supply.to_int()).lte(std::u64::max_value!().to_int()));
    };
    let assets = share_math::assets_for_redemption(shares, total_supply, total_assets);
    let (burned, paid) = (shares.to_int().mul(total_assets.to_int()), assets.to_int());
    // Two inequalities here, not a quotient as the README advises: stated as a quotient, this
    // summary made deposit_then_redeem_spec slow enough to time out. The vault specs state
    // what a redemption pays as a quotient themselves.
    ensures(total_supply != 0 || assets == shares);
    ensures(total_supply == 0 || paid.mul(total_supply.to_int()).lte(burned));
    ensures(
        total_supply == 0 ||
        burned.lt(paid.add(1u64.to_int()).mul(total_supply.to_int())),
    );
    ensures(total_supply == 0 || shares != total_supply || paid == total_assets.to_int());
    assets
}

/// Depositing and redeeming at once never returns more than was paid in.
#[mode(spec), ext(spec(prove, ignore_abort))]
fun deposit_then_redeem_spec(assets: u64, total_supply: u64, total_assets: u128): u64 {
    requires(total_supply > 0);
    let shares = share_math::shares_for_deposit(assets, total_supply, total_assets);
    requires(total_supply.to_int().add(shares.to_int()).lte(std::u64::max_value!().to_int()));
    requires(total_assets.to_int().add(assets.to_int()).lte(std::u128::max_value!().to_int()));
    let returned = share_math::assets_for_redemption(
        shares,
        total_supply + shares,
        total_assets + (assets as u128),
    );
    ensures(returned <= assets);
    returned
}

/// A deposit never lowers the price for the holders already in: (A + a) * S >= A * (S + shares).
#[mode(spec), ext(spec(prove, ignore_abort))]
fun deposit_keeps_price_spec(assets: u64, total_supply: u64, total_assets: u128): u64 {
    requires(total_supply > 0);
    let shares = share_math::shares_for_deposit(assets, total_supply, total_assets);
    let (nav, supply) = (total_assets.to_int(), total_supply.to_int());
    ensures(nav.add(assets.to_int()).mul(supply).gte(nav.mul(supply.add(shares.to_int()))));
    shares
}

/// A redemption never pays more than the vault holds and never lowers the price for the
/// holders who stay: (A - assets) * S >= A * (S - s).
#[mode(spec), ext(spec(prove, ignore_abort))]
fun redemption_keeps_price_spec(shares: u64, total_supply: u64, total_assets: u128): u64 {
    requires(shares <= total_supply);
    requires(total_supply > 0);
    let assets = share_math::assets_for_redemption(shares, total_supply, total_assets);
    let (nav, supply) = (total_assets.to_int(), total_supply.to_int());
    ensures(assets.to_int().lte(nav));
    ensures(nav.sub(assets.to_int()).mul(supply).gte(nav.mul(supply.sub(shares.to_int()))));
    assets
}
