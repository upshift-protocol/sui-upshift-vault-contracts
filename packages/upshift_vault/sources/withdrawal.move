// SPDX-License-Identifier: BUSL-1.1

/// Defines derived withdrawal requests with escrowed share balances.
/// Records payout, finalizer, timing and the withdrawal cap for each request. Payout,
/// finalizer, expiry and cap never change; eligibility can only be brought forward.
///
/// A request's object ID is derived from the Vault ID and (owner, request_id).
/// The key is claimed once and stays claimed after the request is destroyed,
/// so an owner can never reuse a request ID within a vault.
///
/// The vault authorizes creation, expedition, finalization and cancellation, and checks
/// amounts, addresses and limits; this module only stamps and stores them.
module upshift_vault::withdrawal;

use sui::{balance::Balance, clock::Clock, derived_object};

use fun derived_object::claim as UID.claim;
use fun derived_object::derive_address as ID.derive_address;

#[error(code = 0)]
const ETimingOverflow: vector<u8> = b"Request eligibility or expiry time overflows";

/// Vault derivation key combining the request owner and owner-selected numeric ID.
public struct RequestKey(address, u64) has copy, drop, store;

/// Independently shared escrow; only finalization or owner cancellation consumes it.
/// Payout, finalizer, expiry and cap are immutable after creation; eligibility can only move
/// earlier.
public struct WithdrawalRequest<phantom Share> has key {
    id: UID,
    vault_id: ID,
    owner: address,
    /// Owner-selected numeric ID used in derivation, separate from the object ID.
    request_id: u64,
    /// Escrowed minted shares; creation does not burn them.
    shares: Balance<Share>,
    payout: address,
    /// None allows anyone. Otherwise only the owner or the named finalizer may finalize until
    /// one day after eligibility; from then on anyone may, unless the request has expired.
    finalizer: Option<address>,
    requested_at_ms: u64,
    /// Unix time after the stamped cooldown, in milliseconds; an expedition moves it earlier.
    eligible_at_ms: u64,
    /// None represents no expiry; otherwise the deadline is stamped at creation.
    expires_at_ms: Option<u64>,
    /// The vault's gross withdrawal cap at creation; a later, lower cap does not apply.
    max_withdrawal_amount: u64,
}

/// Derive a unique request ID and escrow shares without changing supply.
/// Stamp eligibility, expiry and the withdrawal cap using the settings at creation;
/// a zero fulfillment window means the request never expires.
/// Aborts if the owner/request-ID key has ever been claimed, even by a completed request.
public(package) fun new<Share>(
    vault_uid: &mut UID,
    shares: Balance<Share>,
    owner: address,
    request_id: u64,
    payout: address,
    finalizer: Option<address>,
    cooldown_ms: u64,
    fulfillment_window_ms: u64,
    max_withdrawal_amount: u64,
    clock: &Clock,
): WithdrawalRequest<Share> {
    let requested_at_ms = clock.timestamp_ms();
    let eligible_at_ms = requested_at_ms
        .checked_add(cooldown_ms)
        .destroy_or!(abort ETimingOverflow);
    let expires_at_ms = if (fulfillment_window_ms == 0) {
        option::none()
    } else {
        option::some(eligible_at_ms
            .checked_add(fulfillment_window_ms)
            .destroy_or!(abort ETimingOverflow))
    };
    let vault_id = vault_uid.to_inner();
    WithdrawalRequest {
        id: vault_uid.claim(RequestKey(owner, request_id)),
        vault_id,
        owner,
        request_id,
        shares,
        payout,
        finalizer,
        requested_at_ms,
        eligible_at_ms,
        expires_at_ms,
        max_withdrawal_amount,
    }
}

/// Share a newly created request in the same PTB as escrow creation.
public fun share<Share>(request: WithdrawalRequest<Share>) {
    transfer::share_object(request);
}

/// Bring eligibility forward to `now_ms` when it still lies in the future; expiry is unchanged.
/// Returns the previous eligibility time, or none when the request was already eligible.
public(package) fun expedite<Share>(
    request: &mut WithdrawalRequest<Share>,
    now_ms: u64,
): Option<u64> {
    if (now_ms >= request.eligible_at_ms) return option::none();
    let previous_eligible_at_ms = request.eligible_at_ms;
    request.eligible_at_ms = now_ms;
    option::some(previous_eligible_at_ms)
}

/// Derive the request address from Vault ID, owner and numeric request ID.
public fun derive_address(vault_id: ID, owner: address, request_id: u64): address {
    vault_id.derive_address(RequestKey(owner, request_id))
}

/// Delete the request UID and return escrow without burning; callers update vault counters.
public(package) fun destroy<Share>(request: WithdrawalRequest<Share>): Balance<Share> {
    let WithdrawalRequest { id, shares, .. } = request;
    id.delete();
    shares
}

/// Return the ID of the vault the request belongs to.
public fun vault_id<Share>(request: &WithdrawalRequest<Share>): ID {
    request.vault_id
}

/// Return the holder whose shares the request escrows: the sender in a Coin vault, the account owner in a PAS vault.
public fun owner<Share>(request: &WithdrawalRequest<Share>): address {
    request.owner
}

/// Return the owner-selected numeric ID; not the object ID.
public fun request_id<Share>(request: &WithdrawalRequest<Share>): u64 {
    request.request_id
}

/// Return the escrowed share amount.
public fun shares<Share>(request: &WithdrawalRequest<Share>): u64 {
    request.shares.value()
}

/// Return the fixed address that receives the assets.
public fun payout<Share>(request: &WithdrawalRequest<Share>): address {
    request.payout
}

/// Return the fixed finalizer; None permits anyone, while the owner may always finalize.
/// The vault opens every request to anyone one day after it became eligible.
public fun finalizer<Share>(request: &WithdrawalRequest<Share>): Option<address> {
    request.finalizer
}

/// Return the Unix creation time in milliseconds.
public fun requested_at_ms<Share>(request: &WithdrawalRequest<Share>): u64 {
    request.requested_at_ms
}

/// Return the Unix time in milliseconds from which the request can be finalized.
public fun eligible_at_ms<Share>(request: &WithdrawalRequest<Share>): u64 {
    request.eligible_at_ms
}

/// Return the fixed Unix expiry in milliseconds, or None for an unlimited fulfillment window.
public fun expires_at_ms<Share>(request: &WithdrawalRequest<Share>): Option<u64> {
    request.expires_at_ms
}

/// Return the gross withdrawal cap stamped at creation.
public fun max_withdrawal_amount<Share>(request: &WithdrawalRequest<Share>): u64 {
    request.max_withdrawal_amount
}
