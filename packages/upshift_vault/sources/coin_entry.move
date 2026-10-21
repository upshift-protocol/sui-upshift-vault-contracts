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

use fun create_vault as Registry.create_vault;
use fun deposit_checked as Vault.deposit_checked;
use fun redeem_checked as Vault.redeem_checked;
use fun share_vault as Vault.share_vault;
use fun vault::new_coin as Registry.new_coin_vault;

#[error(code = 0)]
const EPasVault: vector<u8> = b"Vault holds PAS shares; use pas_entry";

/// Create a Coin vault; share the returned object in the same PTB.
/// Pending: creation authority and activation prerequisites.
public fun create_vault<Asset, Share: key>(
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
    registry.new_coin_vault(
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
/// Aborts for a retired version or a PAS vault, so later code decides what an unshared vault must satisfy.
public fun share_vault<Asset, Share>(vault: Vault<Asset, Share>, registry: &Registry) {
    registry.assert_valid_version();
    assert!(!vault.is_pas(), EPasVault);
    vault.share();
}

/// Create and share a Coin vault atomically; return its object ID.
/// Pending: creation authority and activation prerequisites.
public fun create_vault_and_share<Asset, Share: key>(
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
    let vault = registry.create_vault(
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
    vault.share_vault(registry);
    vault_id
}

/// Deposit assets and return shares for PTB composition.
/// Aborts if paused or outside the minimum, the per-call maximum or the vault's deposit cap.
public fun deposit<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    ctx: &mut TxContext,
): Coin<Share> {
    assert!(!vault.is_pas(), EPasVault);
    vault.deposit_checked(registry, payment, 0, ctx)
}

/// Burn shares for a net asset Coin; only available without an attached queue.
/// Aborts if paused, above the gross withdrawal cap or short of idle liquidity.
public fun redeem<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Coin<Share>,
    ctx: &mut TxContext,
): Coin<Asset> {
    assert!(!vault.is_pas(), EPasVault);
    vault.redeem_checked(registry, shares, 0, ctx)
}

/// Deposit with the same limits as deposit; aborts below min_shares_out.
public fun deposit_checked<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    min_shares_out: u64,
    ctx: &mut TxContext,
): Coin<Share> {
    assert!(!vault.is_pas(), EPasVault);
    // A Coin deposit is paid by the sender and returns its shares to the same PTB.
    vault
        .deposit(registry, payment.into_balance(), ctx.sender(), ctx.sender(), min_shares_out)
        .into_coin(ctx)
}

/// Redeem with the same limits as redeem; aborts below min_assets_out after fees.
public fun redeem_checked<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Coin<Share>,
    min_assets_out: u64,
    ctx: &mut TxContext,
): Coin<Asset> {
    assert!(!vault.is_pas(), EPasVault);
    vault
        .redeem(registry, shares.into_balance(), ctx.sender(), ctx.sender(), min_assets_out)
        .into_coin(ctx)
}

/// Escrow shares without burning; share the derived request in the same PTB.
/// Aborts if paused, no queue is attached or the current gross cap is exceeded.
public fun request_withdrawal<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Coin<Share>,
    request_id: u64,
    payout: address,
    finalizer: Option<address>,
    clock: &Clock,
    ctx: &TxContext,
): WithdrawalRequest<Share> {
    assert!(!vault.is_pas(), EPasVault);
    vault.request_withdrawal(
        registry,
        shares.into_balance(),
        ctx.sender(),
        request_id,
        payout,
        finalizer,
        clock,
    )
}

/// Cancel a request and return its escrowed share Coin to the sender.
/// Aborts unless the sender owns the request; cancellation remains available while paused.
public fun cancel_withdrawal<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    ctx: &mut TxContext,
): Coin<Share> {
    assert!(!vault.is_pas(), EPasVault);
    vault.cancel_withdrawal(registry, request, ctx.sender()).into_coin(ctx)
}
