/// Defines vault creation and user operations for Coin shares.
/// Returns Coin values and newly created objects for PTB composition.
module upshift_vault::coin_entry;

use sui::{clock::Clock, coin::{Coin, TreasuryCap}, coin_registry::{Currency, MetadataCap}};
use upshift_vault::{
    auth::Auth,
    registry::Registry,
    roles::VaultCreatorRole,
    vault::{Self, Vault},
    vault_params::VaultParams,
    withdrawal::WithdrawalRequest
};

#[error(code = 0)]
const EPasVault: vector<u8> = b"Vault uses PAS shares";

/// Create a Coin vault; share the returned object in the same PTB.
/// Pending: creation authority and activation prerequisites.
public fun create_vault<Asset, Share>(
    registry: &mut Registry,
    treasury_cap: TreasuryCap<Share>,
    metadata_cap: MetadataCap<Share>,
    asset_currency: &Currency<Asset>,
    share_currency: &Currency<Share>,
    auth: &Auth<Registry, VaultCreatorRole>,
    params: VaultParams,
    clock: &Clock,
    ctx: &mut TxContext,
): Vault<Asset, Share> {
    vault::new_coin(
        registry,
        treasury_cap,
        metadata_cap,
        asset_currency,
        share_currency,
        auth,
        params,
        clock,
        ctx,
    )
}

/// Share a newly created Coin vault in the creation PTB.
/// Aborts for PAS mode; both capability fields must already be attached.
public fun share_vault<Asset, Share>(vault: Vault<Asset, Share>) {
    assert!(!vault.is_pas(), EPasVault);
    vault.share();
}

/// Create and share a Coin vault atomically; return its object ID.
/// Pending: creation authority and activation prerequisites.
public fun create_vault_and_share<Asset, Share>(
    registry: &mut Registry,
    treasury_cap: TreasuryCap<Share>,
    metadata_cap: MetadataCap<Share>,
    asset_currency: &Currency<Asset>,
    share_currency: &Currency<Share>,
    auth: &Auth<Registry, VaultCreatorRole>,
    params: VaultParams,
    clock: &Clock,
    ctx: &mut TxContext,
): ID {
    let vault = create_vault(
        registry,
        treasury_cap,
        metadata_cap,
        asset_currency,
        share_currency,
        auth,
        params,
        clock,
        ctx,
    );
    let vault_id = object::id(&vault);
    share_vault(vault);
    vault_id
}

/// Deposit assets and return shares for PTB composition.
/// Aborts if paused or outside the minimum, transaction or vault deposit limits.
public fun deposit<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Share> {
    deposit_checked(vault, registry, payment, 0, clock, ctx)
}

/// Burn shares for a net asset Coin; only available without an attached queue.
/// Aborts if paused, above the gross withdrawal cap or short of idle liquidity.
public fun redeem<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Coin<Share>,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Asset> {
    redeem_checked(vault, registry, shares, 0, clock, ctx)
}

/// Deposit with the same limits as deposit; aborts below min_shares_out.
public fun deposit_checked<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    min_shares_out: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Share> {
    // A Coin deposit is paid by the sender and returns its shares to the same PTB.
    let sender = ctx.sender();
    vault
        .deposit(registry, payment.into_balance(), sender, sender, min_shares_out, clock)
        .into_coin(ctx)
}

/// Redeem with the same limits as redeem; aborts below min_assets_out after fees.
public fun redeem_checked<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Coin<Share>,
    min_assets_out: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): Coin<Asset> {
    let sender = ctx.sender();
    vault
        .redeem(registry, shares.into_balance(), sender, sender, min_assets_out, clock)
        .into_coin(ctx)
}

/// Escrow shares without burning; share the derived request in the same PTB.
/// Aborts if paused, no queue is attached or the current gross cap is exceeded.
public fun request_withdrawal<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _shares: Coin<Share>,
    _request_id: u64,
    _payout: address,
    _finalizer: Option<address>,
    _clock: &Clock,
    _ctx: &mut TxContext,
): WithdrawalRequest<Share> {
    abort
}

/// Cancel a request and return its escrowed share Coin to the sender.
/// Aborts unless the sender owns the request; cancellation remains available while paused.
public fun cancel_withdrawal<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _request: WithdrawalRequest<Share>,
    _ctx: &mut TxContext,
): Coin<Share> {
    abort
}
