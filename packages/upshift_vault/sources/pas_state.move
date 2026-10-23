/// Defines the keys and per-address allocation a PAS vault stores in its dynamic fields.
/// An allocation caps how much of the deposit cap one address may have deposited, in basis
/// points, and counts what that address has deposited so far.
/// This module only computes; the vault module reads and writes the fields.
module upshift_vault::pas_state;

/// Basis points that make up the whole deposit cap.
const FULL_BPS: u64 = 10_000;

#[error(code = 0)]
const EInvalidBps: vector<u8> = b"Allocation basis points exceed 10000";
#[error(code = 1)]
const EAboveAllocation: vector<u8> = b"Deposit exceeds the address's allocation";

/// Dynamic-field key of the vault's PAS policy capability.
public struct PolicyCapKey() has copy, drop, store;

/// Dynamic-field key of one address's allocation.
public struct AllocationKey(address) has copy, drop, store;

/// Share of the deposit cap one address may use, and the assets it has deposited so far.
/// The address is listed while `bps` is above zero; `deposited` is kept when it is delisted.
public struct Allocation has copy, drop, store {
    bps: u64,
    deposited: u64,
}

public(package) fun policy_cap_key(): PolicyCapKey {
    PolicyCapKey()
}

public(package) fun allocation_key(addr: address): AllocationKey {
    AllocationKey(addr)
}

/// Aborts if `bps` is above 10000.
public(package) fun new_allocation(bps: u64, deposited: u64): Allocation {
    assert!(bps <= FULL_BPS, EInvalidBps);
    Allocation { bps, deposited }
}

public(package) fun bps(allocation: &Allocation): u64 {
    allocation.bps
}

public(package) fun deposited(allocation: &Allocation): u64 {
    allocation.deposited
}

/// Return whether the address may use the vault, that is whether `bps` is above zero.
public(package) fun is_listed(allocation: &Allocation): bool {
    allocation.bps > 0
}

/// Return ceil(deposit_cap * bps / 10000), or none when it is not limited:
/// at full basis points or without a deposit cap.
public(package) fun limit(allocation: &Allocation, deposit_cap: u64): Option<u64> {
    if (allocation.bps == FULL_BPS || deposit_cap == 0) return option::none();
    let (cap, bps) = (deposit_cap as u128, allocation.bps as u128);
    option::some((cap * bps).div_ceil(FULL_BPS as u128) as u64)
}

/// Aborts if `bps` is above 10000.
public(package) fun set_bps(allocation: &mut Allocation, bps: u64) {
    assert!(bps <= FULL_BPS, EInvalidBps);
    allocation.bps = bps;
}

public(package) fun set_deposited(allocation: &mut Allocation, deposited: u64) {
    allocation.deposited = deposited;
}

/// Add `assets` to the deposited amount. Aborts if a limit applies and the new amount is above it.
/// Without a limit the amount is still counted.
public(package) fun record_deposit(allocation: &mut Allocation, assets: u64, deposit_cap: u64) {
    let deposited = allocation.deposited + assets;
    let limit = allocation.limit(deposit_cap);
    assert!(limit.is_none() || deposited <= *limit.borrow(), EAboveAllocation);
    allocation.deposited = deposited;
}

/// Subtract `assets` from the deposited amount, stopping at zero.
public(package) fun record_withdrawal(allocation: &mut Allocation, assets: u64) {
    allocation.deposited = allocation.deposited.saturating_sub(assets);
}
