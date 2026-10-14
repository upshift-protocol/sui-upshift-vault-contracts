/// The two share conversions, proven here as well so that the ledger specs can use them as
/// summaries of the calls inside deposit, redeem and finalize.
module upshift_vault_ledger_specs::share_math_specs;

use upshift_vault::share_math;

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, ensures};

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
    ensures(total_supply != 0 || assets == shares);
    // Stated as a quotient here only: the vault specs state what a redemption pays the same
    // way. In `upshift_vault_specs` this line slows the deposit-then-redeem proof down.
    ensures(total_supply == 0 || paid == burned.div(total_supply.to_int()));
    ensures(total_supply == 0 || paid.mul(total_supply.to_int()).lte(burned));
    ensures(
        total_supply == 0 ||
        burned.lt(paid.add(1u64.to_int()).mul(total_supply.to_int())),
    );
    ensures(total_supply == 0 || shares != total_supply || paid == total_assets.to_int());
    assets
}
