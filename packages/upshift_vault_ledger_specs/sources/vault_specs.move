/// Bookkeeping of the vault functions that move funds: how each ledger field changes when the
/// call succeeds, and for redemptions what is paid and that the price does not fall.
/// Abort conditions are not specified here.
///
/// Every spec assumes that the TreasuryCap is attached to the vault, as it is from creation
/// on, and proves that it still is afterwards: reading the supply aborts without it.
module upshift_vault_ledger_specs::vault_specs;

use sui::{balance::Balance, clock::Clock, coin::Coin};
use upshift_vault::{
    auth::Auth,
    fees::Collector,
    registry::Registry,
    roles::OperatorRole,
    vault::Vault,
    withdrawal::WithdrawalRequest
};

#[mode(spec), ext(spec_only)]
use prover::prover::{ensures, forall, requires};
#[mode(spec), ext(spec_only)]
use prover::vector_iter::{sum, sum_range};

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
/// nothing else.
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
    // The price does not fall for the holders who stay.
    ensures(nav.mul(old_supply.to_int()).gte(old_nav.mul(vault.total_supply().to_int())));
    // What left the NAV, the payout plus the fee, is floor(burned * NAV / supply).
    let gross = old_nav.sub(nav);
    let value = burned.to_int().mul(old_nav);
    ensures(gross.mul(old_supply.to_int()).lte(value));
    ensures(value.lt(gross.add(1u64.to_int()).mul(old_supply.to_int())));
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
    // The price does not fall for the holders who stay.
    ensures(nav.mul(old_supply.to_int()).gte(old_nav.mul(vault.total_supply().to_int())));
    // What left idle is floor(burned * NAV / supply).
    let paid = old_idle.to_int().sub(vault.idle_assets().to_int());
    let value = burned.to_int().mul(old_nav);
    ensures(paid.mul(old_supply.to_int()).lte(value));
    ensures(value.lt(paid.add(1u64.to_int()).mul(old_supply.to_int())));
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
    vault.charge_performance_fees(registry, clock);
    ensures(vault.has_treasury_cap());
    ensures(vault.idle_assets() <= old_idle);
    ensures(vault.deployed_aum() == old_deployed);
    ensures(vault.total_supply() == old_supply);
    ensures(vault.total_collectable_fees() == old_fees);
    ensures(vault.pending_requests() == old_requests);
    ensures(vault.pending_shares() == old_shares);
}

/// Holds before every step of the loop that totals the payouts in collect_fees. `v__4` is the
/// name the compiler gives to the vector that `fold!` reads from.
#[mode(spec), ext(spec_only(loop_inv(target = upshift_vault::vault::collect_fees)), pure)]
fun collect_fees_loop_inv(
    payouts: &vector<u64>,
    v__4: &vector<u64>,
    acc: u64,
    i: u64,
    stop: u64,
): bool {
    is_running_total(payouts, v__4, acc, i, stop)
}

/// Holds before every step of the loop that totals the payouts in deposit.
#[mode(spec), ext(spec_only(loop_inv(target = upshift_vault::vault::deposit)), pure)]
fun deposit_loop_inv(
    payouts: &vector<u64>,
    v__4: &vector<u64>,
    acc: u64,
    i: u64,
    stop: u64,
): bool {
    is_running_total(payouts, v__4, acc, i, stop)
}

/// Whether `acc` is the total of the first `i` elements of `all`, with the others waiting in
/// `rest`, last first: the state of `all.fold!(0, |sum, x| sum + x)` after `i` steps.
/// A vector that a loop without an invariant produced has an unknown length in the prover,
/// even a negative one; the fold then takes no step, which `i == 0` admits.
#[mode(spec), ext(spec_only, pure)]
fun is_running_total(all: &vector<u64>, rest: &vector<u64>, acc: u64, i: u64, stop: u64): bool {
    (i == 0 || i <= stop) && stop == all.length() &&
    rest.length().to_int().add(i.to_int()) == stop.to_int() &&
    forall!<u64>(|k| is_reversed_rest(*k, rest, all)) &&
    acc.to_int() == sum_range(all, 0, i)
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
