/// Defines vault creation, user flows and transfer approvals for PAS shares.
/// Keeps unlock approval internal and uses explicit Account destinations.
/// Every function is a package-only stub: a public signature could not change after the
/// first publish, and the PAS inputs are not final.
/// Pending: whether PAS is included in the Phase 1 release.
module upshift_vault::pas_entry;

use pas::{
    account::Account,
    namespace::Namespace,
    policy::Policy,
    request::Request,
    send_funds::SendFunds,
    unlock_funds::UnlockFunds
};
use sui::{
    balance::Balance,
    clock::Clock,
    coin::{Coin, TreasuryCap},
    coin_registry::{Currency, MetadataCap}
};
use upshift_vault::{
    auth::Auth,
    registry::Registry,
    roles::VaultCreatorRole,
    vault::Vault,
    vault_params::VaultParams,
    withdrawal::WithdrawalRequest
};

/// Module-owned transfer approval witness; never returned to callers.
public struct ShareTransferApproval<phantom Share> has drop {}
/// Module-owned unlock approval witness; issuance stays in the redemption/escrow path.
public struct ShareUnlockApproval<phantom Share> has drop {}

/// Create a PAS vault and Policy; share both objects in the same PTB.
/// Pending: creation authority, activation and PAS policy/recovery settings.
public(package) fun create_vault<Asset, Share>(
    _registry: &mut Registry,
    _namespace: &mut Namespace,
    _treasury_cap: TreasuryCap<Share>,
    _metadata_cap: MetadataCap<Share>,
    _asset_currency: &Currency<Asset>,
    _share_currency: &Currency<Share>,
    _auth: &Auth<Registry, VaultCreatorRole>,
    _params: VaultParams,
    _clock: &Clock,
    _ctx: &mut TxContext,
): (Vault<Asset, Share>, Policy<Balance<Share>>) {
    abort
}

/// Share a newly created PAS vault and its Policy in the creation PTB.
/// Aborts for Coin mode or a mismatched Policy; both capability fields must be attached.
public(package) fun share_vault<Asset, Share>(
    _vault: Vault<Asset, Share>,
    _policy: Policy<Balance<Share>>,
) {
    abort
}

/// Create and share a PAS vault and Policy atomically; return (vault ID, policy ID).
/// Pending: creation authority, activation and PAS policy/recovery settings.
public(package) fun create_vault_and_share<Asset, Share>(
    _registry: &mut Registry,
    _namespace: &mut Namespace,
    _treasury_cap: TreasuryCap<Share>,
    _metadata_cap: MetadataCap<Share>,
    _asset_currency: &Currency<Asset>,
    _share_currency: &Currency<Share>,
    _auth: &Auth<Registry, VaultCreatorRole>,
    _params: VaultParams,
    _clock: &Clock,
    _ctx: &mut TxContext,
): (ID, ID) {
    abort
}

/// Deposit assets and deliver shares to the receiver Account.
/// Aborts if paused, outside deposit limits or payer/receiver permissioning fails.
public(package) fun deposit<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _payment: Coin<Asset>,
    _receiver: &Account,
    _ctx: &mut TxContext,
) {
    abort
}

/// Redeem an unlock request into a net asset Coin using the matching Policy.
/// Aborts unless its owner is the sender; instant-redemption limits and permissioning apply.
public(package) fun redeem<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _request: Request<UnlockFunds<Balance<Share>>>,
    _policy: &Policy<Balance<Share>>,
    _ctx: &mut TxContext,
): Coin<Asset> {
    abort
}

/// Deposit assets and deliver shares to the receiver Account.
/// Aborts if paused, outside deposit limits or payer/receiver permissioning fails.
/// Also aborts if minted shares fall below min_shares_out.
public(package) fun deposit_checked<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _payment: Coin<Asset>,
    _receiver: &Account,
    _min_shares_out: u64,
    _ctx: &mut TxContext,
) {
    abort
}

/// Redeem an unlock request into a net asset Coin using the matching Policy.
/// Aborts unless its owner is the sender; instant-redemption limits and permissioning apply.
/// Also aborts if the net payout falls below min_assets_out.
public(package) fun redeem_checked<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _request: Request<UnlockFunds<Balance<Share>>>,
    _policy: &Policy<Balance<Share>>,
    _min_assets_out: u64,
    _ctx: &mut TxContext,
): Coin<Asset> {
    abort
}

/// Escrow an unlock request without burning; share the returned request in the same PTB.
/// Aborts for a non-owner sender, pause, missing queue, permissioning or gross-cap failure.
public(package) fun request_withdrawal<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _request: Request<UnlockFunds<Balance<Share>>>,
    _policy: &Policy<Balance<Share>>,
    _request_id: u64,
    _payout: address,
    _finalizer: Option<address>,
    _clock: &Clock,
    _ctx: &mut TxContext,
): WithdrawalRequest<Share> {
    abort
}

/// Cancel a request and restore escrow only to its owner Account, even while paused.
/// Aborts for a non-owner sender or mismatched Account.
/// Pending: the PAS escrow-return approval path for a de-listed owner.
public(package) fun cancel_withdrawal<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _request: WithdrawalRequest<Share>,
    _owner_account: &Account,
    _ctx: &mut TxContext,
) {
    abort
}

/// Approve a transfer under the vault permissioning rules, including while paused.
/// Aborts if required sender/recipient membership checks fail.
/// The approval witness never leaves this module.
public(package) fun approve_transfer<Asset, Share>(
    _vault: &Vault<Asset, Share>,
    _registry: &Registry,
    _request: &mut Request<SendFunds<Balance<Share>>>,
) {
    abort
}

/// Approve unlocks internally for redemption and queue escrow only.
/// Aborts if holder/recipient permissioning or Registry version checks fail.
#[allow(unused_function)]
fun approve_unlock<Asset, Share>(
    _vault: &Vault<Asset, Share>,
    _registry: &Registry,
    _request: &mut Request<UnlockFunds<Balance<Share>>>,
    _recipient: address,
) {
    abort
}
