/// Defines derived withdrawal requests with escrowed share balances.
/// Records immutable payout, finalizer and timing for each request.

#[allow(unused_field)]
module upshift_vault::withdrawal;

use sui::{balance::Balance, clock::Clock};

/// Vault derivation key combining the request owner and owner-selected numeric ID.
public struct RequestKey(address, u64) has copy, drop, store;

/// Independently shared escrow; only finalization or owner cancellation consumes it.
/// Payout, finalizer and timing are immutable after creation.
public struct WithdrawalRequest<phantom Share> has key {
    id: UID,
    vault_id: ID,
    owner: address,
    /// Owner-selected numeric ID used in derivation, separate from the object ID.
    request_id: u64,
    /// Escrowed minted shares; creation does not burn them.
    shares: Balance<Share>,
    payout: address,
    /// None allows anyone; otherwise only the owner or named finalizer may finalize.
    finalizer: Option<address>,
    requested_at_ms: u64,
    /// Unix time after the stamped cooldown, in milliseconds.
    eligible_at_ms: u64,
    /// None represents no expiry; otherwise the deadline is stamped at creation.
    expires_at_ms: Option<u64>,
}

/// Derive a unique request ID and escrow shares without changing supply.
/// Stamp immutable eligibility and expiry using the settings at creation.
/// Aborts if the owner/request-ID key has ever been claimed, even by a completed request.
public(package) fun new<Share>(
    _vault_uid: &mut UID,
    _shares: Balance<Share>,
    _owner: address,
    _request_id: u64,
    _payout: address,
    _finalizer: Option<address>,
    _cooldown_ms: u64,
    _fulfillment_window_ms: u64,
    _clock: &Clock,
): WithdrawalRequest<Share> {
    abort
}

/// Share a newly created request in the same PTB as escrow creation.
public fun share<Share>(_request: WithdrawalRequest<Share>) {
    abort
}

/// Derive the request address from Vault ID, owner and numeric request ID.
public fun derive_address(_vault_id: ID, _owner: address, _request_id: u64): address {
    abort
}

/// Delete the request UID and return escrow without burning; callers update vault counters.
public(package) fun destroy<Share>(_request: WithdrawalRequest<Share>): Balance<Share> {
    abort
}

public fun vault_id<Share>(_request: &WithdrawalRequest<Share>): ID {
    abort
}

public fun owner<Share>(_request: &WithdrawalRequest<Share>): address {
    abort
}

public fun request_id<Share>(_request: &WithdrawalRequest<Share>): u64 {
    abort
}

public fun shares<Share>(_request: &WithdrawalRequest<Share>): u64 {
    abort
}

public fun payout<Share>(_request: &WithdrawalRequest<Share>): address {
    abort
}

/// Return the fixed finalizer; None permits anyone, while the owner may always finalize.
public fun finalizer<Share>(_request: &WithdrawalRequest<Share>): Option<address> {
    abort
}

public fun requested_at_ms<Share>(_request: &WithdrawalRequest<Share>): u64 {
    abort
}

public fun eligible_at_ms<Share>(_request: &WithdrawalRequest<Share>): u64 {
    abort
}

/// Return the fixed Unix expiry in milliseconds, or None for an unlimited fulfillment window.
public fun expires_at_ms<Share>(_request: &WithdrawalRequest<Share>): Option<u64> {
    abort
}
