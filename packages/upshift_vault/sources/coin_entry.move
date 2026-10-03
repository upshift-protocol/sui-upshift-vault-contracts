/// Defines vault creation and user operations for Coin shares.
/// Returns Coin values and newly created objects for PTB composition.
module upshift_vault::coin_entry;

use sui::{clock::Clock, coin::{Coin, TreasuryCap}, coin_registry::{Currency, MetadataCap}};
use upshift_vault::{
    auth::Auth,
    registry::Registry,
    roles::VaultCreatorRole,
    vault::Vault,
    vault_config::VaultConfig,
    withdrawal::WithdrawalRequest
};

/// Create a Coin vault; share the returned object in the same PTB.
/// Pending: creation authority and activation prerequisites.
public fun create_vault<Asset, Share>(
    _registry: &mut Registry,
    _treasury_cap: TreasuryCap<Share>,
    _metadata_cap: MetadataCap<Share>,
    _asset_currency: &Currency<Asset>,
    _share_currency: &Currency<Share>,
    _auth: &Auth<Registry, VaultCreatorRole>,
    _config: VaultConfig,
    _clock: &Clock,
    _ctx: &mut TxContext,
): Vault<Asset, Share> {
    abort
}

/// Share a newly created Coin vault in the creation PTB.
/// Aborts for PAS mode; both capability fields must already be attached.
public fun share_vault<Asset, Share>(_vault: Vault<Asset, Share>) {
    abort
}

/// Create and share a Coin vault atomically; return its object ID.
/// Pending: creation authority and activation prerequisites.
public fun create_vault_and_share<Asset, Share>(
    _registry: &mut Registry,
    _treasury_cap: TreasuryCap<Share>,
    _metadata_cap: MetadataCap<Share>,
    _asset_currency: &Currency<Asset>,
    _share_currency: &Currency<Share>,
    _auth: &Auth<Registry, VaultCreatorRole>,
    _config: VaultConfig,
    _clock: &Clock,
    _ctx: &mut TxContext,
): ID {
    abort
}

/// Deposit assets and return shares for PTB composition.
/// Aborts if paused or outside the minimum, transaction or vault deposit limits.
public fun deposit<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _payment: Coin<Asset>,
    _clock: &Clock,
    _ctx: &mut TxContext,
): Coin<Share> {
    abort
}

/// Burn shares for a net asset Coin; only available without an attached queue.
/// Aborts if paused, above the gross withdrawal cap or short of idle liquidity.
public fun redeem<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _shares: Coin<Share>,
    _clock: &Clock,
    _ctx: &mut TxContext,
): Coin<Asset> {
    abort
}

/// Deposit with the same limits as deposit; aborts below min_shares_out.
public fun deposit_checked<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _payment: Coin<Asset>,
    _min_shares_out: u64,
    _clock: &Clock,
    _ctx: &mut TxContext,
): Coin<Share> {
    abort
}

/// Redeem with the same limits as redeem; aborts below min_assets_out after fees.
public fun redeem_checked<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _shares: Coin<Share>,
    _min_assets_out: u64,
    _clock: &Clock,
    _ctx: &mut TxContext,
): Coin<Asset> {
    abort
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
