// SPDX-License-Identifier: BUSL-1.1

/// Proves the arithmetic of a PAS vault's per-address allocation: the deposit limit, and how a
/// deposit and a withdrawal change the assets counted as deposited.
///
/// An allocation's basis points are at most 10,000: the constructor and `set_bps` reject more,
/// and no other function changes them. The specs of the limit and of a deposit take that as
/// given.
module upshift_vault_specs::pas_state_specs;

use upshift_vault::pas_state::{Self, Allocation};

#[mode(spec), ext(spec_only)]
use prover::prover::{asserts, ensures, requires};

#[mode(spec), ext(spec_only)]
const FULL_BPS: u64 = 10_000;

/// In full: a new allocation aborts exactly above 10,000 basis points and stores what it is
/// given.
#[mode(spec), ext(spec(prove, target = upshift_vault::pas_state::new_allocation))]
fun new_allocation_spec(bps: u64, deposited: u64): Allocation {
    asserts(bps <= FULL_BPS);
    let allocation = pas_state::new_allocation(bps, deposited);
    ensures(allocation.bps() == bps);
    ensures(allocation.deposited() == deposited);
    allocation
}

/// In full: setting the basis points aborts exactly above 10,000 and changes nothing else.
#[mode(spec), ext(spec(prove, target = upshift_vault::pas_state::set_bps))]
fun set_bps_spec(allocation: &mut Allocation, bps: u64) {
    asserts(bps <= FULL_BPS);
    let deposited = allocation.deposited();
    allocation.set_bps(bps);
    ensures(allocation.bps() == bps);
    ensures(allocation.deposited() == deposited);
}

/// In full: overwriting the assets deposited never aborts and leaves the basis points.
#[mode(spec), ext(spec(prove, target = upshift_vault::pas_state::set_deposited))]
fun set_deposited_spec(allocation: &mut Allocation, deposited: u64) {
    let bps = allocation.bps();
    allocation.set_deposited(deposited);
    ensures(allocation.bps() == bps);
    ensures(allocation.deposited() == deposited);
}

/// In full: below 10,000 basis points the limit is deposit_cap * bps / 10,000 rounded up, and so
/// at most the deposit cap; at 10,000 there is none. It never aborts.
#[mode(spec), ext(spec(prove, target = upshift_vault::pas_state::limit))]
fun limit_spec(allocation: &Allocation, deposit_cap: u64): Option<u64> {
    requires(allocation.bps() <= FULL_BPS);
    let full = FULL_BPS.to_int();
    let rounded_up = deposit_cap
        .to_int()
        .mul(allocation.bps().to_int())
        .add(full.sub(1u64.to_int()))
        .div(full);
    let limit = allocation.limit(deposit_cap);
    let value = limit.get_with_default(0);
    ensures(limit.is_none() == (allocation.bps() == FULL_BPS));
    ensures(limit.is_none() || value.to_int() == rounded_up);
    ensures(limit.is_none() || value <= deposit_cap);
    limit
}

/// In full: a deposit adds the assets to the amount deposited, and aborts exactly when the sum
/// does not fit u64 or, below 10,000 basis points, is above the limit. It leaves the basis
/// points.
#[mode(spec), ext(spec(prove, target = upshift_vault::pas_state::record_deposit))]
fun record_deposit_spec(allocation: &mut Allocation, assets: u64, deposit_cap: u64) {
    requires(allocation.bps() <= FULL_BPS);
    let (bps, full) = (allocation.bps(), FULL_BPS.to_int());
    let sum = allocation.deposited().to_int().add(assets.to_int());
    let limit = deposit_cap.to_int().mul(bps.to_int()).add(full.sub(1u64.to_int())).div(full);
    asserts(sum.lte(std::u64::max_value!().to_int()));
    asserts(bps == FULL_BPS || sum.lte(limit));
    allocation.record_deposit(assets, deposit_cap);
    ensures(allocation.deposited().to_int() == sum);
    ensures(allocation.bps() == bps);
}

/// In full: a withdrawal subtracts the assets from the amount deposited, stopping at zero. It
/// never aborts and leaves the basis points.
#[mode(spec), ext(spec(prove, target = upshift_vault::pas_state::record_withdrawal))]
fun record_withdrawal_spec(allocation: &mut Allocation, assets: u64) {
    let (bps, deposited) = (allocation.bps(), allocation.deposited());
    allocation.record_withdrawal(assets);
    ensures(
        deposited < assets ||
        allocation.deposited().to_int() == deposited.to_int().sub(assets.to_int()),
    );
    ensures(deposited >= assets || allocation.deposited() == 0);
    ensures(allocation.bps() == bps);
}
