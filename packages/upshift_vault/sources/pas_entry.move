/// Defines vault creation, the user and Owner entry points, transfer approval and reads for
/// PAS (Permissioned Asset Standard) shares.
/// The shares of a PAS vault stay in PAS accounts, so their transfers need the approvals below.
module upshift_vault::pas_entry;

use pas::{
    account::Account,
    clawback_funds::{Self, ClawbackFunds},
    namespace::Namespace,
    policy::{Self, Policy},
    request::Request,
    send_funds::SendFunds,
    templates::{PAS, Templates},
    unlock_funds::{Self, UnlockFunds}
};
use ptb::ptb;
use std::type_name;
use sui::{
    balance::Balance,
    clock::Clock,
    coin::{Coin, TreasuryCap},
    coin_registry::{Currency, MetadataCap}
};
use upshift_vault::{
    auth::Auth,
    events,
    registry::Registry,
    roles::{OwnerRole, VaultCreatorRole},
    vault::{Self, Vault},
    vault_params::VaultParams,
    withdrawal::WithdrawalRequest
};

use fun cancel_into_account as Vault.cancel_into_account;
use fun vault::new as Registry.new_vault;

/// Name that the Move Registry (MVR) resolves to this package, used by the transfer template.
const PACKAGE_NAME: vector<u8> = b"@upshiftfinance/vault";
/// Oldest compatibility version that may create PAS vaults. Earlier versions are retired first,
/// so that no code that predates PAS can handle a PAS vault.
const PAS_MIN_VERSION: u64 = 2;

#[error(code = 0)]
const EPasNotActive: vector<u8> = b"Earlier package versions must be retired before PAS vaults";
#[error(code = 1)]
const ENotPasVault: vector<u8> = b"Vault has no PAS policy";
#[error(code = 2)]
const ENotListed: vector<u8> = b"Address is not listed for this vault";
#[error(code = 3)]
const EWrongAccount: vector<u8> = b"Account belongs to another owner than the request";
#[error(code = 4)]
const ENoAllocation: vector<u8> = b"Address has no allocation";

/// Approval of a transfer of Share from a PAS account.
public struct ShareTransferApproval<phantom Share>() has drop;

/// Approval of an unlock of Share in a PAS account.
public struct ShareUnlockApproval<phantom Share>() has drop;

/// Approval of a clawback of Share from a PAS account.
public struct ShareClawbackApproval<phantom Share>() has drop;

/// Create a PAS vault and its Policy; share both in the same PTB with share_vault.
/// Aborts unless earlier package versions are retired.
/// Pending: creation authority and activation prerequisites.
public fun create_vault<Asset, Share: key>(
    registry: &mut Registry,
    namespace: &mut Namespace,
    templates: &mut Templates,
    mut treasury_cap: TreasuryCap<Share>,
    metadata_cap: MetadataCap<Share>,
    asset_currency: &Currency<Asset>,
    share_currency: &Currency<Share>,
    auth: &Auth<Registry, VaultCreatorRole>,
    params: VaultParams,
    clock: &Clock,
    ctx: &mut TxContext,
): (Vault<Asset, Share>, Policy<Balance<Share>>) {
    registry.assert_valid_version();
    assert!(registry.min_version() >= PAS_MIN_VERSION, EPasNotActive);

    let (mut policy, policy_cap) = policy::new_for_currency(namespace, &mut treasury_cap, true);
    policy.set_required_approval<_, ShareTransferApproval<Share>>(
        &policy_cap,
        b"send_funds".to_string(),
    );
    policy.set_required_approval<_, ShareUnlockApproval<Share>>(
        &policy_cap,
        b"unlock_funds".to_string(),
    );
    policy.set_required_approval<_, ShareClawbackApproval<Share>>(
        &policy_cap,
        b"clawback_funds".to_string(),
    );

    let mut vault = registry.new_vault(
        treasury_cap,
        metadata_cap,
        asset_currency,
        share_currency,
        auth,
        params,
        clock,
        ctx,
    );
    vault.attach_policy_cap(policy_cap);

    // A transfer of the shares calls approve_transfer on this vault, with the Registry for the
    // version check, and the PAS request.
    let command = ptb::move_call(
        PACKAGE_NAME.to_string(),
        b"pas_entry".to_string(),
        b"approve_transfer".to_string(),
        vector[
            ptb::object_by_id(object::id(&vault)),
            ptb::object_by_id(object::id(registry)),
            ptb::ext_input<PAS>(b"request".to_string()),
        ],
        vector[
            type_name::with_defining_ids<Asset>().into_string().to_string(),
            type_name::with_defining_ids<Share>().into_string().to_string(),
        ],
    );
    templates.set_template_command(internal::permit<ShareTransferApproval<Share>>(), command);

    events::emit_pas_vault_created<Asset, Share>(object::id(&vault), object::id(&policy));
    (vault, policy)
}

/// Share a PAS vault and its Policy in the creation PTB.
/// Aborts for a retired version, or for a vault without a PAS policy.
public fun share_vault<Asset, Share>(
    vault: Vault<Asset, Share>,
    policy: Policy<Balance<Share>>,
    registry: &Registry,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    vault.share();
    policy.share();
}

/// Create and share a PAS vault and its Policy atomically; return their object IDs.
/// Pending: creation authority and activation prerequisites.
public fun create_vault_and_share<Asset, Share: key>(
    registry: &mut Registry,
    namespace: &mut Namespace,
    templates: &mut Templates,
    treasury_cap: TreasuryCap<Share>,
    metadata_cap: MetadataCap<Share>,
    asset_currency: &Currency<Asset>,
    share_currency: &Currency<Share>,
    auth: &Auth<Registry, VaultCreatorRole>,
    params: VaultParams,
    clock: &Clock,
    ctx: &mut TxContext,
): (ID, ID) {
    let (vault, policy) = create_vault(
        registry,
        namespace,
        templates,
        treasury_cap,
        metadata_cap,
        asset_currency,
        share_currency,
        auth,
        params,
        clock,
        ctx,
    );
    let (vault_id, policy_id) = (object::id(&vault), object::id(&policy));
    share_vault(vault, policy, registry);
    (vault_id, policy_id)
}

/// Set the address's allocation to `bps` basis points of the deposit cap; zero removes it from
/// the list but keeps the assets it has deposited. An unchanged value emits no event.
/// Aborts above 10,000 basis points.
public fun set_allowed<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    addr: address,
    bps: u64,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    // An address without an entry starts from a zero allocation, so zero adds no entry for it.
    let mut allocation = vault.allocation(addr);
    if (allocation.bps() == bps) return;
    allocation.set_bps(bps);
    vault.set_allocation(addr, allocation);
    events::emit_allocation_updated<Asset, Share>(object::id(vault), addr, bps);
}

/// Overwrite the assets counted as deposited by an address that has an allocation. An unchanged
/// value emits no event.
public fun set_deposited<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    addr: address,
    deposited: u64,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    assert!(vault.has_allocation(addr), ENoAllocation);
    let mut allocation = vault.allocation(addr);
    if (allocation.deposited() == deposited) return;
    allocation.set_deposited(deposited);
    vault.set_allocation(addr, allocation);
    events::emit_deposited_set<Asset, Share>(object::id(vault), addr, deposited);
}

/// Deposit assets paid by the sender into the receiver's PAS account; the shares stay there.
/// Both the sender and the receiver must be listed. The deposit counts against the receiver's
/// allocation. Aborts below min_shares_out.
public fun deposit<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    receiver: &Account,
    min_shares_out: u64,
    ctx: &TxContext,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    assert!(vault.is_listed(ctx.sender()), ENotListed);
    assert!(vault.is_listed(receiver.owner()), ENotListed);
    let shares = vault.deposit(
        registry,
        payment.into_balance(),
        ctx.sender(),
        receiver.owner(),
        min_shares_out,
    );
    receiver.deposit_balance(shares);
}

/// Redeem unlocked shares of a listed holder for assets paid to the sender, who must be listed
/// too: an object's account is unlocked by whoever holds the object. The holder's deposited
/// assets fall by the gross assets. Aborts below min_assets_out.
public fun redeem<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    policy: &Policy<Balance<Share>>,
    mut request: Request<UnlockFunds<Balance<Share>>>,
    min_assets_out: u64,
    ctx: &mut TxContext,
): Coin<Asset> {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    let holder = request.data().owner();
    assert!(vault.is_listed(holder), ENotListed);
    assert!(vault.is_listed(ctx.sender()), ENotListed);
    request.approve(ShareUnlockApproval<Share>());
    let shares = unlock_funds::resolve(request, policy);
    vault.redeem(registry, shares, holder, ctx.sender(), min_assets_out).into_coin(ctx)
}

/// Escrow unlocked shares of a listed owner in a withdrawal request paid out to a listed address.
/// Aborts unless the vault has a withdrawal queue.
public fun request_withdrawal<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    policy: &Policy<Balance<Share>>,
    mut request: Request<UnlockFunds<Balance<Share>>>,
    request_id: u64,
    payout: address,
    finalizer: Option<address>,
    clock: &Clock,
): WithdrawalRequest<Share> {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    let owner = request.data().owner();
    assert!(vault.is_listed(owner), ENotListed);
    assert!(vault.is_listed(payout), ENotListed);
    request.approve(ShareUnlockApproval<Share>());
    let shares = unlock_funds::resolve(request, policy);
    vault.request_withdrawal(registry, shares, owner, request_id, payout, finalizer, clock)
}

/// Cancel a request of the sender and return its shares to the owner's account.
/// Aborts for an account of another owner, or when the owner is not listed.
public fun cancel_withdrawal<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    owner_account: &Account,
    ctx: &TxContext,
) {
    vault.cancel_into_account(registry, request, owner_account, ctx.sender());
}

/// Cancel a request of an object, which proves itself with its UID, and return its shares to the
/// object's account. Aborts for another owner's request, an account of another owner, or when the
/// object is not listed.
public fun cancel_withdrawal_as_object<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    owner_account: &Account,
    uid: &mut UID,
) {
    vault.cancel_into_account(registry, request, owner_account, uid.to_address());
}

/// Move shares clawed back from an account into the Owner's own account. Allocations stay as
/// they are and the shares are not burned.
public fun clawback<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    auth: &Auth<Share, OwnerRole>,
    policy: &Policy<Balance<Share>>,
    mut request: Request<ClawbackFunds<Balance<Share>>>,
    to: &Account,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    assert!(to.owner() == auth.addr(), EWrongAccount);
    let from = request.data().owner();
    request.approve(ShareClawbackApproval<Share>());
    let shares = clawback_funds::resolve(request, policy);
    events::emit_shares_seized<Asset, Share>(
        object::id(vault),
        from,
        auth.addr(),
        shares.value(),
        option::none(),
    );
    to.deposit_balance(shares);
}

/// Cancel a withdrawal request of any owner, expired or not and listed or not, and move its
/// shares into the Owner's own account. Allocations stay as they are.
public fun seize_request<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    auth: &Auth<Share, OwnerRole>,
    request: WithdrawalRequest<Share>,
    to: &Account,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    assert!(to.owner() == auth.addr(), EWrongAccount);
    let (from, request_id) = (request.owner(), object::id(&request));
    let shares = vault.close_seized_request(registry, request);
    events::emit_shares_seized<Asset, Share>(
        object::id(vault),
        from,
        auth.addr(),
        shares.value(),
        option::some(request_id),
    );
    to.deposit_balance(shares);
}

/// Approve a transfer of shares between two listed addresses; the wallet resolves the request.
/// Allocations stay as they are, and transfers run while the vault is paused.
/// Aborts when the sender or the recipient is not listed.
public fun approve_transfer<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    request: &mut Request<SendFunds<Balance<Share>>>,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    assert!(vault.is_listed(request.data().sender()), ENotListed);
    assert!(vault.is_listed(request.data().recipient()), ENotListed);
    request.approve(ShareTransferApproval<Share>());
}

/// Whether the vault was created with a PAS policy.
public fun is_pas<Asset, Share>(vault: &Vault<Asset, Share>): bool {
    vault.is_pas()
}

/// Whether the address may use the vault, that is its allocation is above zero basis points.
public fun is_listed<Asset, Share>(vault: &Vault<Asset, Share>, addr: address): bool {
    vault.is_listed(addr)
}

/// The address's allocation as (basis points, assets deposited); zeros when it has none.
public fun allocation<Asset, Share>(vault: &Vault<Asset, Share>, addr: address): (u64, u64) {
    let allocation = vault.allocation(addr);
    (allocation.bps(), allocation.deposited())
}

/// Shared body of the cancellations. `canceller` is the address the caller has proven, the
/// sender or an object, and must own the request.
fun cancel_into_account<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    owner_account: &Account,
    canceller: address,
) {
    registry.assert_valid_version();
    assert!(vault.is_pas(), ENotPasVault);
    assert!(owner_account.owner() == request.owner(), EWrongAccount);
    assert!(vault.is_listed(request.owner()), ENotListed);
    let shares = vault.cancel_withdrawal(registry, request, canceller);
    owner_account.deposit_balance(shares);
}
