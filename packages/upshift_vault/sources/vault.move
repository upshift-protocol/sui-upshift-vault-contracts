// SPDX-License-Identifier: BUSL-1.1

/// Defines the state of a single-asset vault.
/// Provides accounting, governance, capital movement and queue interfaces.
module upshift_vault::vault;

use pas::policy::PolicyCap;
use std::{string::String, type_name};
use sui::{
    balance::{Self, Balance},
    clock::Clock,
    coin::{Self, Coin, TreasuryCap},
    coin_registry::{Currency, MetadataCap},
    deny_list::DenyList,
    derived_object,
    dynamic_field as df,
    dynamic_object_field as dof,
    table::{Self, Table}
};
use upshift_vault::{
    aum_limits::{Self, AumLimits},
    auth::{Self, Auth},
    events,
    fees::{Self, Collector, FeeState},
    pas_state::{Self, Allocation},
    registry::Registry,
    roles::{Self, Roles, OwnerRole, OperatorRole, PauserRole, VaultCreatorRole},
    share_math,
    timelock,
    vault_params::VaultParams,
    withdrawal::{Self, WithdrawalRequest}
};

use fun auth::new as Roles.new_auth;
use fun derived_object::claim as UID.claim;
use fun derived_object::derive_address as ID.derive_address;
use fun dof::add as UID.add;
use fun dof::borrow as UID.borrow;
use fun dof::borrow_mut as UID.borrow_mut;
use fun fees::contains_address as vector.contains_address;
use fun fees::total as vector.total;
use fun may_finalize as WithdrawalRequest.may_finalize;
use fun timelock::cancel as UID.cancel_change;
use fun timelock::execute as UID.execute_change;
use fun timelock::expires_at_ms as UID.change_expires_at_ms;
use fun timelock::pending_value as UID.pending_change;
use fun timelock::ready_at_ms as UID.change_ready_at_ms;
use fun timelock::schedule as UID.schedule_change;
use fun withdrawal::derive_address as ID.derive_withdrawal_address;

const MAX_COOLDOWN_MS: u64 = 2_592_000_000; // 30 days
const MAX_FULFILLMENT_WINDOW_MS: u64 = 7_776_000_000; // 90 days
/// The delay has no setter, so a value that cannot be waited out would fix the rate for good.
const MAX_TIMELOCK_DELAY_MS: u64 = 2_592_000_000; // 30 days
/// Largest decimals of a share and its asset; share_math prices nothing above it.
const MAX_DECIMALS: u8 = 18;
/// How long after eligibility only the request owner and its named finalizer may finalize.
const FINALIZER_EXCLUSIVE_MS: u64 = 86_400_000; // 1 day
/// Action name carried by the events of a timelocked management-fee change.
const MANAGEMENT_FEE_ACTION: vector<u8> = b"management_fee";

#[error(code = 0)]
const EDecimalsMismatch: vector<u8> = b"Asset and share currencies must have the same decimals";
#[error(code = 1)]
const ENonzeroShareSupply: vector<u8> = b"Share supply must be zero at vault creation";
#[error(code = 2)]
const ECooldownTooLong: vector<u8> = b"Cooldown must not exceed 30 days";
#[error(code = 3)]
const EFulfillmentWindowTooLong: vector<u8> = b"Fulfillment window must be zero or at most 90 days";
#[error(code = 4)]
const EPaused: vector<u8> = b"Vault is paused";
#[error(code = 5)]
const EBelowMinDeposit: vector<u8> = b"Deposit is below the minimum deposit";
#[error(code = 6)]
const EAboveMaxDeposit: vector<u8> = b"Deposit exceeds the per-call maximum";
#[error(code = 7)]
const EDepositCapExceeded: vector<u8> = b"Deposit would exceed the vault deposit cap";
#[error(code = 8)]
const ESlippageExceeded: vector<u8> = b"Output is below the caller's minimum";
#[error(code = 9)]
const EZeroShares: vector<u8> = b"Deposit mints no shares";
#[error(code = 10)]
const EZeroAssets: vector<u8> = b"Redemption pays no assets";
#[error(code = 11)]
const EQueueAttached: vector<u8> =
    b"Instant redemption is unavailable while a withdrawal queue is attached";
#[error(code = 12)]
const EAboveMaxWithdrawal: vector<u8> = b"Gross assets exceed the per-call maximum";
#[error(code = 13)]
const EInsufficientLiquidity: vector<u8> = b"Idle capital is insufficient";
#[error(code = 14)]
const EQueueNotAttached: vector<u8> = b"Withdrawal requests need an attached queue";
#[error(code = 15)]
const EEmptyRequest: vector<u8> = b"A withdrawal request must escrow shares";
#[error(code = 16)]
const EInvalidPayout: vector<u8> =
    b"Payout must not be the zero, vault, Registry or request address";
#[error(code = 17)]
const ENotRequestOwner: vector<u8> = b"Only the request owner may cancel";
#[error(code = 18)]
const ENotFinalizer: vector<u8> = b"Only the request owner or its finalizer may finalize";
#[error(code = 19)]
const ENotEligibleYet: vector<u8> = b"Cooldown has not elapsed";
#[error(code = 20)]
const ERequestExpired: vector<u8> = b"Fulfillment window has passed";
#[error(code = 21)]
const EInvalidSubaccount: vector<u8> =
    b"Subaccount must not be the zero, vault or Registry address";
#[error(code = 22)]
const ESubaccountNotRegistered: vector<u8> = b"Subaccount is not registered";
#[error(code = 23)]
const EZeroAmount: vector<u8> = b"Amount must not be zero";
#[error(code = 24)]
const EReturnExceedsDeployedAum: vector<u8> = b"Return exceeds deployed AUM; report the gain first";
#[error(code = 25)]
const EAumIncreaseWhilePaused: vector<u8> = b"Deployed AUM cannot be increased while paused";
#[error(code = 26)]
const ENoFeeCollectors: vector<u8> = b"No fee collectors are set";
#[error(code = 27)]
const EInvalidFeeRecipient: vector<u8> = b"Fee recipient must not be the vault or Registry address";
#[error(code = 28)]
const ETimelockDelayTooLong: vector<u8> = b"Timelock delay must not exceed 30 days";
#[error(code = 29)]
const EFeePoolExceedsAssets: vector<u8> =
    b"Collectable fees exceed the vault's assets; a deposit now would pay for them";
#[error(code = 30)]
const EZeroTransactionLimit: vector<u8> =
    b"Per-call deposit and withdrawal limits must be at least 1";
#[error(code = 31)]
const EWrongVault: vector<u8> = b"Withdrawal request belongs to another vault";
#[error(code = 32)]
const ERegulatedShare: vector<u8> = b"Share currency must not be regulated";
#[error(code = 33)]
const EInvalidOwner: vector<u8> = b"Owner must not be the vault or Registry address";
#[error(code = 34)]
const EDecimalsTooLarge: vector<u8> = b"Share and asset decimals must not exceed 18";
#[error(code = 35)]
const ENotPauser: vector<u8> = b"Only the Owner or a Pauser may pause";
#[error(code = 36)]
const ENotListed: vector<u8> = b"Address is not listed for this vault";
#[error(code = 37)]
const EPasVault: vector<u8> = b"Vault holds PAS shares; use pas_entry";
#[error(code = 38)]
const ESubaccountDenied: vector<u8> = b"Subaccount is on the asset's deny list";
#[error(code = 39)]
const EAssetPaused: vector<u8> = b"The asset's issuer has paused it";

// === Types ===

/// Registry derivation key allowing one vault per share type.
public struct VaultKey<phantom Share>() has copy, drop, store;
/// Dynamic object field key for the vault's share minting capability.
public struct TreasuryCapKey() has copy, drop, store;
/// Dynamic object field key for the vault's share metadata capability.
public struct MetadataCapKey() has copy, drop, store;
/// Dynamic-field key for the pending management-fee rate in basis points.
public struct MgmtFeeKey() has copy, drop, store;

/// Shared single-asset ledger owning share capabilities as dynamic object fields.
/// Only the vault mints or burns shares; queued escrow remains in total supply.
public struct Vault<phantom Asset, phantom Share> has key {
    id: UID,
    roles: Roles,
    decimals: u8,
    /// Tracked idle capital; direct transfers to the vault address are outside this ledger.
    idle: Balance<Asset>,
    /// Aggregate Operator-reported deployed value in asset base units; no external oracle.
    deployed_aum: u64,
    /// Unpaid management and instant-redemption fees deducted from NAV.
    total_collectable_fees: u64,
    min_deposit: u64,
    deposit_cap: u64,
    max_deposit_amount: u64,
    max_withdrawal_amount: u64,
    /// Bounds on Operator AUM reports and the state of their 24-hour window.
    aum_limits: AumLimits,
    paused: bool,
    /// Registered capital destinations; the value is always true.
    subaccounts: Table<address, bool>,
    subaccount_count: u64,
    queue_attached: bool,
    cooldown_ms: u64,
    fulfillment_window_ms: u64,
    pending_requests: u64,
    /// Escrowed shares remain minted and included in TreasuryCap supply.
    pending_shares: u64,
    fee_state: FeeState,
    timelock_delay_ms: u64,
}

// === Creation and authorization ===

/// Create a derived vault and attach both share capabilities as dynamic object fields.
/// The creator is the Owner until the Owner in `params` accepts, as in a handover: a
/// mistyped Owner never takes control, and the creator can still pause, configure or
/// nominate again. An Owner in `params` that is the creator is the Owner at once.
/// Aborts for nonzero supply, mismatched decimals or decimals above 18, a regulated share
/// currency, and an Owner that is the vault's or the Registry's own address.
/// The share type must have `key`, as a type registered through the CoinRegistry has. A
/// currency migrated from the legacy coin API has a one-time-witness type and an unknown
/// regulated state, so the check below could not see its deny capability.
/// Pending: creation authority and activation prerequisites.
public(package) fun new<Asset, Share: key>(
    registry: &mut Registry,
    treasury_cap: TreasuryCap<Share>,
    metadata_cap: MetadataCap<Share>,
    asset_currency: &Currency<Asset>,
    share_currency: &Currency<Share>,
    _auth: &Auth<Registry, VaultCreatorRole>,
    params: VaultParams,
    clock: &Clock,
    ctx: &mut TxContext,
): Vault<Asset, Share> {
    // validate vault creation inputs
    registry.assert_valid_version();
    let decimals = share_currency.decimals();
    assert!(asset_currency.decimals() == decimals, EDecimalsMismatch);
    assert!(decimals <= MAX_DECIMALS, EDecimalsTooLarge);
    assert!(treasury_cap.total_supply() == 0, ENonzeroShareSupply);
    // A deny capability held outside the vault could freeze holders that no vault role chose.
    assert!(!share_currency.is_regulated(), ERegulatedShare);
    // Neither address can sign, so the vault could never be configured or handed over.
    let owner = params.owner();
    assert!(
        owner != derive_address<Share>(registry) && owner != object::id_address(registry),
        EInvalidOwner,
    );
    let aum_limits = aum_limits::new(
        params.aum_increase_limit_bps(),
        params.aum_decrease_limit_bps(),
    );
    assert_cooldown(params.cooldown_ms());
    assert_fulfillment_window(params.fulfillment_window_ms());
    assert_timelock_delay(params.timelock_delay_ms());
    assert_transaction_limits(params.max_deposit_amount(), params.max_withdrawal_amount());

    // claim vault id and attach capabilities
    let mut id = registry.uid_mut().claim(VaultKey<Share>());
    let vault_id = id.to_inner();
    id.add(TreasuryCapKey(), treasury_cap);
    id.add(MetadataCapKey(), metadata_cap);

    // emit vault created event, nominate the Owner and grant operators
    let creator = ctx.sender();
    let mut roles = roles::new(option::some(creator), ctx);
    events::emit_vault_created<Asset, Share>(vault_id, creator);
    if (owner != creator) {
        roles.nominate_owner(owner, clock.timestamp_ms());
        let expires_at_ms = roles.pending_owner().destroy_some().expires_at_ms();
        events::emit_owner_nominated<Asset, Share>(vault_id, owner, expires_at_ms);
    };
    params.operators().do_ref!(|operator| {
        if (roles.grant<OperatorRole>(*operator)) {
            events::emit_role_granted(
                vault_id,
                type_name::with_original_ids<OperatorRole>(),
                *operator,
            );
        };
    });

    // An empty vault prices one whole share at par.
    let initial_price = share_math::share_price(0, 0, decimals);
    let vault = Vault {
        id,
        roles,
        decimals,
        idle: balance::zero(),
        deployed_aum: 0,
        total_collectable_fees: 0,
        min_deposit: params.min_deposit(),
        deposit_cap: params.deposit_cap(),
        max_deposit_amount: params.max_deposit_amount(),
        max_withdrawal_amount: params.max_withdrawal_amount(),
        aum_limits,
        paused: false,
        subaccounts: table::new(ctx),
        subaccount_count: 0,
        queue_attached: false,
        cooldown_ms: params.cooldown_ms(),
        fulfillment_window_ms: params.fulfillment_window_ms(),
        pending_requests: 0,
        pending_shares: 0,
        fee_state: fees::new_state(*params.fees(), initial_price, clock.timestamp_ms()),
        timelock_delay_ms: params.timelock_delay_ms(),
    };
    vault.assert_fee_recipients(registry, vault.fee_state.fee_collectors());
    vault.assert_fee_recipients(registry, vault.fee_state.performance_fee_recipients());
    vault
}

/// Share a new vault; both capability fields must already be attached.
public(package) fun share<Asset, Share>(vault: Vault<Asset, Share>) {
    transfer::share_object(vault);
}

/// Derive a vault address from the Registry ID and share type without creating it.
public fun derive_address<Share>(registry: &Registry): address {
    object::id(registry).derive_address(VaultKey<Share>())
}

/// Issue vault-scoped authorization; aborts for a retired version or missing sender role.
public fun auth<Asset, Share, Role: drop>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    ctx: &TxContext,
): Auth<Share, Role> {
    registry.assert_valid_version();
    vault.roles.new_auth(ctx.sender())
}

// === Governance and configuration ===

/// Give an address the Operator role; an address that already holds it changes nothing.
/// Aborts for the zero address. Available while paused.
public fun grant_operator<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    operator: address,
) {
    registry.assert_valid_version();
    if (vault.roles.grant<OperatorRole>(operator)) {
        events::emit_role_granted(
            vault.id.to_inner(),
            type_name::with_original_ids<OperatorRole>(),
            operator,
        );
    };
}

/// Take the Operator role from an address; an address without it changes nothing.
/// The last Operator can be removed, because the Owner can grant the role again.
/// Authorization issued earlier in the same transaction stays usable. Available while paused.
public fun revoke_operator<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    operator: address,
) {
    registry.assert_valid_version();
    if (vault.roles.revoke<OperatorRole>(operator)) {
        events::emit_role_revoked(
            vault.id.to_inner(),
            type_name::with_original_ids<OperatorRole>(),
            operator,
        );
    };
}

/// Give an address the Pauser role; an address that already holds it changes nothing.
/// Aborts for the zero address. Available while paused.
public fun grant_pauser<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    pauser: address,
) {
    registry.assert_valid_version();
    if (vault.roles.grant<PauserRole>(pauser)) {
        events::emit_role_granted(
            vault.id.to_inner(),
            type_name::with_original_ids<PauserRole>(),
            pauser,
        );
    };
}

/// Take the Pauser role from an address; an address without it changes nothing.
/// Authorization issued earlier in the same transaction stays usable. Available while paused.
public fun revoke_pauser<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    pauser: address,
) {
    registry.assert_valid_version();
    if (vault.roles.revoke<PauserRole>(pauser)) {
        events::emit_role_revoked(
            vault.id.to_inner(),
            type_name::with_original_ids<PauserRole>(),
            pauser,
        );
    };
}

/// Nominate a successor; the current Owner remains until acceptance within 24 hours.
/// A new nomination replaces a pending one and restarts the deadline.
/// Aborts for the zero address or the current Owner. Available while paused.
public fun nominate_owner<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    nominee: address,
    clock: &Clock,
) {
    registry.assert_valid_version();
    vault.roles.nominate_owner(nominee, clock.timestamp_ms());
    let expires_at_ms = vault.roles.pending_owner().destroy_some().expires_at_ms();
    events::emit_owner_nominated<Asset, Share>(vault.id.to_inner(), nominee, expires_at_ms);
}

/// Cancel the pending nomination, expired or not; the current Owner is unchanged.
/// Aborts when no nomination is pending. Available while paused.
public fun cancel_owner_nomination<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    registry.assert_valid_version();
    let nomination = vault.roles.cancel_owner_nomination();
    events::emit_owner_nomination_cancelled<Asset, Share>(
        vault.id.to_inner(),
        nomination.nominee(),
    );
}

/// Accept ownership atomically; aborts for a non-nominee sender or expired nomination.
/// Neither address gains or loses the Operator role. Available while paused.
public fun accept_owner<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    clock: &Clock,
    ctx: &TxContext,
) {
    registry.assert_valid_version();
    let (previous_owner, new_owner) = (vault.roles.owner().destroy_some(), ctx.sender());
    vault.roles.accept_owner(new_owner, clock.timestamp_ms());
    events::emit_owner_accepted<Asset, Share>(vault.id.to_inner(), previous_owner, new_owner);
}

/// Block deposits, instant redemptions, new requests and finalization.
/// Cancellation, share transfers and authorized administration remain available, except that
/// an AUM report cannot raise deployed AUM while paused.
/// Role is OwnerRole or PauserRole; any other role aborts. Only the Owner can unpause.
public fun pause<Asset, Share, Role: drop>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, Role>,
) {
    registry.assert_valid_version();
    assert!(roles::can_pause<Role>(), ENotPauser);
    if (!vault.paused) {
        vault.paused = true;
        events::emit_paused<Asset, Share>(vault.id.to_inner());
    };
}

/// Resume user operations under their ordinary limit checks.
public fun unpause<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    registry.assert_valid_version();
    if (vault.paused) {
        vault.paused = false;
        events::emit_unpaused<Asset, Share>(vault.id.to_inner());
    };
}

/// Set the vault-wide deposit cap and the deposit/withdrawal caps of a single call, in asset
/// base units. The caps bound each call, not the total of a transaction that calls twice.
/// A pending request keeps the withdrawal cap of its creation if that is higher.
/// Aborts for a per-call cap of zero. Unchanged caps emit no event.
public fun update_limits<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    deposit_cap: u64,
    max_deposit_amount: u64,
    max_withdrawal_amount: u64,
) {
    registry.assert_valid_version();
    assert_transaction_limits(max_deposit_amount, max_withdrawal_amount);
    let changed =
        vault.deposit_cap != deposit_cap || vault.max_deposit_amount != max_deposit_amount ||
        vault.max_withdrawal_amount != max_withdrawal_amount;
    vault.deposit_cap = deposit_cap;
    vault.max_deposit_amount = max_deposit_amount;
    vault.max_withdrawal_amount = max_withdrawal_amount;
    if (changed) {
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"update_limits".to_string(),
        );
    };
}

/// Set the minimum deposit in asset base units. An unchanged value emits no event.
public fun set_min_deposit<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    amount: u64,
) {
    registry.assert_valid_version();
    if (vault.min_deposit != amount) {
        vault.min_deposit = amount;
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"set_min_deposit".to_string(),
        );
    };
}

/// Set the per-report AUM bounds in basis points; each must be at most 10,000.
/// The cumulative window keeps running. Unchanged bounds emit no event.
public fun set_aum_limits<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    increase_bps: u64,
    decrease_bps: u64,
) {
    registry.assert_valid_version();
    if (vault.aum_limits.set_report_limits(increase_bps, decrease_bps)) {
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"set_aum_limits".to_string(),
        );
    };
}

/// Set the cumulative AUM bounds of the 24-hour window in basis points; each at most 10,000.
/// Closes the current window even for unchanged bounds, so the next report opens a new one.
public fun set_aum_cumulative_limits<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    increase_bps: u64,
    decrease_bps: u64,
) {
    registry.assert_valid_version();
    vault.aum_limits.set_cumulative_limits(increase_bps, decrease_bps);
    events::emit_config_updated<Asset, Share>(
        vault.id.to_inner(),
        b"set_aum_cumulative_limits".to_string(),
    );
}

/// Set the cooldown in milliseconds for new requests; existing timing stays fixed.
/// Aborts above 30 days; zero is allowed. An unchanged value emits no event.
public fun set_cooldown<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    cooldown_ms: u64,
) {
    registry.assert_valid_version();
    assert_cooldown(cooldown_ms);
    if (vault.cooldown_ms != cooldown_ms) {
        vault.cooldown_ms = cooldown_ms;
        events::emit_config_updated<Asset, Share>(vault.id.to_inner(), b"set_cooldown".to_string());
    };
}

/// Set the fulfillment window in milliseconds for new requests; existing timing stays fixed.
/// Zero means a request never expires; otherwise aborts above 90 days.
/// An unchanged value emits no event.
public fun set_fulfillment_window<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    window_ms: u64,
) {
    registry.assert_valid_version();
    assert_fulfillment_window(window_ms);
    if (vault.fulfillment_window_ms != window_ms) {
        vault.fulfillment_window_ms = window_ms;
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"set_fulfillment_window".to_string(),
        );
    };
}

/// Enable queued withdrawal requests in place of instant redemption.
/// Only the Owner may call it; it has no other precondition.
public fun attach_withdrawal_queue<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    registry.assert_valid_version();
    if (!vault.queue_attached) {
        vault.queue_attached = true;
        events::emit_queue_attached<Asset, Share>(vault.id.to_inner());
    };
}

/// Detach the queue for new requests; preserve existing finalize/cancel paths.
/// Only the Owner may call it; the queue can be attached again later.
public fun detach_withdrawal_queue<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    registry.assert_valid_version();
    if (vault.queue_attached) {
        vault.queue_attached = false;
        events::emit_queue_detached<Asset, Share>(vault.id.to_inner());
    };
}

/// Update share name, description and icon URL; symbol and decimals remain immutable.
/// Writes and emits only when a value differs from the Currency. Available while paused.
public fun update_metadata<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    currency: &mut Currency<Share>,
    _auth: &Auth<Share, OwnerRole>,
    name: String,
    description: String,
    icon_url: String,
) {
    registry.assert_valid_version();
    if (
        currency.name() == name && currency.description() == description &&
        currency.icon_url() == icon_url
    ) return;
    let metadata_cap = vault.borrow_metadata_cap();
    currency.set_name(metadata_cap, name);
    currency.set_description(metadata_cap, description);
    currency.set_icon_url(metadata_cap, icon_url);
    events::emit_config_updated<Asset, Share>(vault.id.to_inner(), b"update_metadata".to_string());
}

// === Subaccounts and capital ===

/// Register an approved capital destination; registering it again changes nothing.
/// Aborts for the zero, vault or Registry address.
public fun register_subaccount<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    subaccount: address,
) {
    registry.assert_valid_version();
    assert!(
        subaccount != @0x0 && subaccount != vault.id.to_address() &&
        subaccount != object::id_address(registry),
        EInvalidSubaccount,
    );
    if (!vault.subaccounts.contains(subaccount)) {
        vault.subaccounts.add(subaccount, true);
        vault.subaccount_count = vault.subaccount_count + 1;
        events::emit_subaccount_registered<Asset, Share>(vault.id.to_inner(), subaccount);
    };
}

/// Remove a registered capital destination; an unregistered address changes nothing.
/// Capital already sent there stays in deployed AUM and can still be returned.
public fun deregister_subaccount<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    subaccount: address,
) {
    registry.assert_valid_version();
    if (vault.subaccounts.contains(subaccount)) {
        vault.subaccounts.remove(subaccount);
        vault.subaccount_count = vault.subaccount_count - 1;
        events::emit_subaccount_deregistered<Asset, Share>(vault.id.to_inner(), subaccount);
    };
}

/// Move idle capital to a registered subaccount, increasing deployed AUM.
/// `deny_list` is the system DenyList (0x403).
/// Aborts for an unregistered destination, one on the asset's deny list, an asset its issuer
/// has paused, a zero amount or insufficient idle capital. NAV is unchanged; available while
/// paused.
public fun operator_withdraw<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    deny_list: &DenyList,
    _auth: &Auth<Share, OperatorRole>,
    subaccount: address,
    amount: u64,
) {
    registry.assert_valid_version();
    // With no subaccount registered, every destination fails here.
    assert!(vault.subaccounts.contains(subaccount), ESubaccountNotRegistered);
    // A denied address cannot spend the asset, nor can anyone while the issuer pauses it, so
    // capital sent there could not come back. The next-epoch state also holds a deny or a
    // pause made during the current epoch.
    assert!(
        !coin::deny_list_v2_contains_next_epoch<Asset>(deny_list, subaccount),
        ESubaccountDenied,
    );
    assert!(!coin::deny_list_v2_is_global_pause_enabled_next_epoch<Asset>(deny_list), EAssetPaused);
    assert!(amount > 0, EZeroAmount);
    assert!(amount <= vault.idle.value(), EInsufficientLiquidity);

    vault.deployed_aum = vault.deployed_aum + amount;
    vault.aum_limits.record_deployment(amount);
    // The Operator may not be the destination, so the capital goes to the address balance.
    vault.idle.split(amount).send_funds(subaccount);
    events::emit_operator_withdrew<Asset, Share>(
        vault.id.to_inner(),
        subaccount,
        amount,
        vault.deployed_aum,
        vault.net_assets(),
        vault.total_supply(),
    );
}

/// Return capital to idle, reducing deployed AUM. No subaccount is named: the Coin's
/// origin cannot be verified.
/// Aborts for a zero amount or a return above vault-wide deployed AUM: report a gain
/// before returning it. Available while paused.
public fun operator_deposit<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    _auth: &Auth<Share, OperatorRole>,
) {
    registry.assert_valid_version();
    let amount = payment.value();
    assert!(amount > 0, EZeroAmount);
    assert!(amount <= vault.deployed_aum, EReturnExceedsDeployedAum);

    vault.deployed_aum = vault.deployed_aum - amount;
    vault.aum_limits.record_return(amount);
    vault.idle.join(payment.into_balance());
    events::emit_operator_deposited<Asset, Share>(
        vault.id.to_inner(),
        amount,
        vault.deployed_aum,
        vault.net_assets(),
        vault.total_supply(),
    );
}

/// Replace aggregate deployed AUM with the Operator's report.
/// Aborts above the per-report or cumulative bounds, and for an increase while paused.
/// A report that repeats the current value is not bounded. No value other than zero can be
/// reported while deployed AUM is zero.
/// A report and its reversal may share one transaction with deposits and exits between them, so
/// the bounds, not the timing, cap what an Operator can gain from its own reports.
public fun operator_update_aum<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OperatorRole>,
    new_deployed_aum: u64,
    clock: &Clock,
) {
    registry.assert_valid_version();
    let previous = vault.deployed_aum;
    assert!(!vault.paused || new_deployed_aum <= previous, EAumIncreaseWhilePaused);
    vault.aum_limits.record_report(previous, new_deployed_aum, clock.timestamp_ms());

    vault.deployed_aum = new_deployed_aum;
    events::emit_aum_updated<Asset, Share>(
        vault.id.to_inner(),
        previous,
        new_deployed_aum,
        vault.net_assets(),
        vault.total_supply(),
    );
}

// === Fees and timelocks ===

/// Accrue management fees into the collectable pool; anyone may call.
/// Charges current NAV for the time since the last charge. What that leaves below one unit
/// is carried to the next charge as an amount, and a call that charges nothing emits
/// nothing. Available while paused.
public fun charge_management_fee<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    clock: &Clock,
) {
    registry.assert_valid_version();
    vault.accrue_management_fee(clock);
}

/// Crystallize performance fees and pay recipients from idle capital; anyone may call.
/// Aborts before the watermark window elapses, with no shares outstanding, without a
/// price above the watermark, when a fee leaves a recipient's payout at zero or with
/// insufficient idle capital. With a fee of zero, nothing is paid and the watermark still
/// moves. Management fees are not accrued here. Available while paused.
public fun charge_performance_fees<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    clock: &Clock,
) {
    registry.assert_valid_version();
    let (nav, supply, now_ms) = (vault.net_assets(), vault.total_supply(), clock.timestamp_ms());
    let fee = vault.fee_state.crystallize_performance_fee(nav, supply, vault.decimals, now_ms);
    let recipients = *vault.fee_state.performance_fee_recipients();
    // The remainder of the split stays in idle, with the vault's holders.
    let payouts = fees::split_performance_fee(fee, &recipients);
    let paid = payouts.total();
    assert!(paid <= vault.idle.value(), EInsufficientLiquidity);

    vault.pay_from_idle(recipients, payouts);
    events::emit_performance_fee_charged<Asset, Share>(
        vault.id.to_inner(),
        paid,
        vault.fee_state.high_watermark(),
        now_ms,
        vault.net_assets(),
        vault.total_supply(),
    );
}

/// Distribute collectable fees; anyone may call, and rounding dust stays in the pool.
/// Aborts without collectors or sufficient idle capital. A pool too small to pay any
/// collector is left alone. NAV is unchanged; available while paused.
public fun collect_fees<Asset, Share>(vault: &mut Vault<Asset, Share>, registry: &Registry) {
    registry.assert_valid_version();
    let collectors = *vault.fee_state.fee_collectors();
    assert!(!collectors.is_empty(), ENoFeeCollectors);
    let payouts = fees::split_fee(vault.total_collectable_fees, &collectors);
    let paid = payouts.total();
    if (paid == 0) return;
    assert!(paid <= vault.idle.value(), EInsufficientLiquidity);

    vault.total_collectable_fees = vault.total_collectable_fees - paid;
    vault.pay_from_idle(collectors, payouts);
    events::emit_fees_collected<Asset, Share>(
        vault.id.to_inner(),
        paid,
        vault.total_collectable_fees,
        vault.net_assets(),
        vault.total_supply(),
    );
}

/// Schedule a management-fee rate in basis points; it can be applied once the vault's
/// timelock delay has passed, and for 14 days from then. A change already scheduled is
/// replaced and its delay restarts.
/// Aborts for a rate above 10,000.
public fun schedule_management_fee_change<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    new_rate_bps: u64,
    clock: &Clock,
) {
    registry.assert_valid_version();
    fees::assert_management_fee_bps(new_rate_bps);
    let delay_ms = vault.timelock_delay_ms;
    let (ready_at_ms, _) = vault.id.schedule_change(MgmtFeeKey(), new_rate_bps, delay_ms, clock);
    let expires_at_ms = vault.id.change_expires_at_ms<_, u64>(MgmtFeeKey()).destroy_some();
    events::emit_change_scheduled<Asset, Share>(
        vault.id.to_inner(),
        MANAGEMENT_FEE_ACTION.to_string(),
        new_rate_bps,
        ready_at_ms,
        expires_at_ms,
    );
}

/// Apply a ready management-fee change after accruing at the old rate.
/// Aborts if no change is scheduled, its timelock has not elapsed, or it has expired.
public fun execute_management_fee_change<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    clock: &Clock,
) {
    registry.assert_valid_version();
    let new_rate_bps = vault.id.execute_change(MgmtFeeKey(), clock);
    // Fees up to now are charged at the old rate before it is replaced.
    vault.accrue_management_fee(clock);
    let previous = vault.fee_state.management_fee_bps();
    vault.fee_state.set_management_fee_bps(new_rate_bps);
    events::emit_change_executed<Asset, Share>(
        vault.id.to_inner(),
        MANAGEMENT_FEE_ACTION.to_string(),
        previous,
        new_rate_bps,
    );
}

/// Remove the scheduled management-fee change without applying its rate.
/// Aborts if no change is scheduled.
public fun cancel_management_fee_change<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    registry.assert_valid_version();
    let rate_bps = vault.id.cancel_change(MgmtFeeKey());
    events::emit_change_cancelled<Asset, Share>(
        vault.id.to_inner(),
        MANAGEMENT_FEE_ACTION.to_string(),
        rate_bps,
    );
}

/// Update the performance-fee rate in millionths without a timelock; at most 1,000,000.
/// Gains not yet crystallized are charged at the new rate. An unchanged rate emits no event.
public fun update_performance_fee<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    new_rate: u64,
) {
    registry.assert_valid_version();
    if (vault.fee_state.set_performance_fee_rate(new_rate)) {
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"update_performance_fee".to_string(),
        );
    };
}

/// Update the instant-redemption rate in basis points without a timelock; at most 10,000.
/// It applies from the next redemption. An unchanged rate emits no event.
public fun update_instant_redemption_fee<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    new_rate_bps: u64,
) {
    registry.assert_valid_version();
    if (vault.fee_state.set_instant_redemption_fee_bps(new_rate_bps)) {
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"update_instant_redemption_fee".to_string(),
        );
    };
}

/// Replace collectable-fee recipients; percentages must total 1,000,000.
/// Aborts for an empty list or one naming the vault or the Registry. An unchanged list
/// emits no event.
public fun update_fee_collectors<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    collectors: vector<Collector>,
) {
    registry.assert_valid_version();
    vault.assert_fee_recipients(registry, &collectors);
    if (vault.fee_state.set_fee_collectors(collectors)) {
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"update_fee_collectors".to_string(),
        );
    };
}

/// Replace performance-fee recipients; percentages must total 1,000,000.
/// Aborts for an empty list or one naming the vault or the Registry. An unchanged list
/// emits no event.
public fun update_performance_fee_collectors<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    collectors: vector<Collector>,
) {
    registry.assert_valid_version();
    vault.assert_fee_recipients(registry, &collectors);
    if (vault.fee_state.set_performance_fee_recipients(collectors)) {
        events::emit_config_updated<Asset, Share>(
            vault.id.to_inner(),
            b"update_performance_fee_collectors".to_string(),
        );
    };
}

// === Withdrawal expedition ===

/// Bring a pending request's eligibility forward to now, so that it can be finalized at once.
/// Expiry, payout and finalizer stay as they are. A named finalizer's one day of exclusive
/// right runs from the new eligibility.
/// A request that is already eligible changes nothing and emits nothing. Available while paused.
public fun expedite_withdrawal<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    request: &mut WithdrawalRequest<Share>,
    clock: &Clock,
) {
    vault.expedite(registry, request, clock);
}

/// Operator counterpart of expedite_withdrawal; the behavior is the same.
public fun operator_expedite_withdrawal<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    _auth: &Auth<Share, OperatorRole>,
    request: &mut WithdrawalRequest<Share>,
    clock: &Clock,
) {
    vault.expedite(registry, request, clock);
}

// === User flows ===

/// Burn escrow, consume the request and send the current gross payout without a fee.
/// The request owner may call it, and so may its named finalizer, or anyone when none is
/// named. One day after the request became eligible, anyone may call it, unless it has
/// expired by then.
/// Aborts if paused, outside the request window, unauthorized or underfunded, or above the
/// gross withdrawal cap: the higher of the request's and the current one.
public fun finalize_withdrawal<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    clock: &Clock,
    ctx: &TxContext,
) {
    vault.finalize_withdrawal_checked(registry, request, 0, clock, ctx)
}

/// finalize_withdrawal with a minimum payout: aborts when the request would pay less.
public fun finalize_withdrawal_checked<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    min_assets_out: u64,
    clock: &Clock,
    ctx: &TxContext,
) {
    registry.assert_valid_version();
    assert!(!vault.paused, EPaused);
    vault.assert_own_request(&request);
    let now_ms = clock.timestamp_ms();
    // A request left eligible is an option to leave at a moment of the holder's choosing, so
    // the finalizer's exclusive right ends and anyone may complete the withdrawal.
    let open_to_anyone =
        now_ms >= request.eligible_at_ms() &&
        now_ms - request.eligible_at_ms() >= FINALIZER_EXCLUSIVE_MS;
    assert!(request.may_finalize(ctx.sender()) || open_to_anyone, ENotFinalizer);
    assert!(now_ms >= request.eligible_at_ms(), ENotEligibleYet);
    request.expires_at_ms().do!(|expires_at_ms| assert!(now_ms < expires_at_ms, ERequestExpired));
    let (owner, payout) = (request.owner(), request.payout());
    // A PAS vault pays only listed addresses, and the check precedes the burn and the payout.
    if (vault.is_pas()) {
        vault.assert_listed(owner);
        vault.assert_listed(payout);
    };
    let burned = request.shares();
    // Valued at the price of this moment. A cap lowered after the request does not apply to it,
    // as a changed cooldown or fulfillment window does not.
    let assets = vault.assets_for(burned);
    assert!(
        assets <= request.max_withdrawal_amount().max(vault.max_withdrawal_amount),
        EAboveMaxWithdrawal,
    );
    // A caller who set a minimum sees the slippage error, including for a zero payout.
    assert!(assets >= min_assets_out, ESlippageExceeded);
    assert!(assets > 0, EZeroAssets);
    assert!(assets <= vault.idle.value(), EInsufficientLiquidity);

    let request_id = object::id(&request);
    vault.borrow_treasury_cap_mut().supply_mut().decrease_supply(request.destroy());
    vault.close_request(burned);
    vault.release_allocation(owner, assets);
    // The caller may not be the recipient, so the payout goes to the address balance.
    vault.idle.split(assets).send_funds(payout);
    events::emit_withdrawal_finalized<Asset, Share>(
        vault.id.to_inner(),
        request_id,
        owner,
        payout,
        burned,
        assets,
        vault.net_assets(),
        vault.total_supply(),
    );
}

/// Mint shares for a Balance using current NAV and supply. The performance fee is left to
/// charge_performance_fees, so a depositor above the watermark shares it.
/// Aborts for pause, deposit-limit or minimum-output failure; with no shares outstanding
/// while collectable fees exceed the vault's assets; and with shares outstanding while they
/// reach them, as the share price is then undefined.
public(package) fun deposit<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Balance<Asset>,
    payer: address,
    receiver: address,
    min_shares_out: u64,
): Balance<Share> {
    registry.assert_valid_version();
    assert!(!vault.paused, EPaused);
    let assets = payment.value();
    assert!(assets >= vault.min_deposit, EBelowMinDeposit);
    assert!(assets <= vault.max_deposit_amount, EAboveMaxDeposit);
    assert!(
        vault.net_assets() + (assets as u128) <= (vault.deposit_cap as u128),
        EDepositCapExceeded,
    );
    let shares = vault.shares_for(assets);
    if (vault.total_supply() == 0) {
        // The first shares are priced at par, as if every unpaid fee were covered. Fees the
        // assets do not cover would be paid out of this deposit.
        assert!(vault.covers_collectable_fees(), EFeePoolExceedsAssets);
        // New holders enter at par, so their gains are measured from par. A watermark left by
        // earlier holders would keep performance fees off until the price passed it.
        let (par, previous) = (
            share_math::share_price(0, 0, vault.decimals),
            vault.fee_state.high_watermark(),
        );
        vault.fee_state.reset_high_watermark(par);
        if (previous != par) {
            events::emit_high_watermark_reset<Asset, Share>(vault.id.to_inner(), previous, par);
        };
    };
    // A caller who set a minimum sees the slippage error, including for a zero mint.
    assert!(shares >= min_shares_out, ESlippageExceeded);
    assert!(shares > 0, EZeroShares);

    if (vault.is_pas()) {
        // The receiver's allocation limits what it deposits, whoever pays.
        let mut allocation = vault.allocation(receiver);
        allocation.record_deposit(assets, vault.deposit_cap);
        vault.set_allocation(receiver, allocation);
    };
    vault.idle.join(payment);
    let minted = vault.borrow_treasury_cap_mut().mint_balance(shares);
    events::emit_deposited<Asset, Share>(
        vault.id.to_inner(),
        payer,
        receiver,
        assets,
        shares,
        vault.net_assets(),
        vault.total_supply(),
    );
    minted
}

/// Burn shares for a net Balance; credit the instant fee to the collectable pool.
/// Aborts for pause, an attached queue, gross-cap, liquidity or output failure.
public(package) fun redeem<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Balance<Share>,
    holder: address,
    recipient: address,
    min_assets_out: u64,
): Balance<Asset> {
    registry.assert_valid_version();
    assert!(!vault.paused, EPaused);
    assert!(!vault.queue_attached, EQueueAttached);
    let burned = shares.value();
    let gross = vault.assets_for(burned);
    // The cap applies to gross assets, before the instant-redemption fee.
    assert!(gross <= vault.max_withdrawal_amount, EAboveMaxWithdrawal);
    let fee = vault.instant_fee(gross);
    let net = gross - fee;
    // A caller who set a minimum sees the slippage error, including for a zero payout.
    assert!(net >= min_assets_out, ESlippageExceeded);
    assert!(net > 0, EZeroAssets);
    assert!(net <= vault.idle.value(), EInsufficientLiquidity);

    vault.borrow_treasury_cap_mut().supply_mut().decrease_supply(shares);
    vault.release_allocation(holder, gross);
    let payout = vault.idle.split(net);
    // The fee stays in idle and is netted out of NAV until it is collected.
    vault.total_collectable_fees = vault.total_collectable_fees + fee;
    events::emit_redeemed<Asset, Share>(
        vault.id.to_inner(),
        holder,
        recipient,
        burned,
        gross,
        net,
        fee,
        vault.net_assets(),
        vault.total_supply(),
    );
    payout
}

/// Escrow shares at the current gross-cap check without reserving liquidity or fixing price.
/// Aborts for pause, no queue, an empty request, an unreachable payout or the gross cap.
public(package) fun request_withdrawal<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Balance<Share>,
    owner: address,
    request_id: u64,
    payout: address,
    finalizer: Option<address>,
    clock: &Clock,
): WithdrawalRequest<Share> {
    registry.assert_valid_version();
    assert!(!vault.paused, EPaused);
    assert!(vault.queue_attached, EQueueNotAttached);
    let escrowed = shares.value();
    assert!(escrowed > 0, EEmptyRequest);
    // A payout to the vault, the Registry or the request itself could never be recovered.
    assert!(
        payout != @0x0 && payout != vault.id.to_address() &&
        payout != object::id_address(registry) &&
        payout != vault.id.to_inner().derive_withdrawal_address(owner, request_id),
        EInvalidPayout,
    );
    assert!(vault.assets_for(escrowed) <= vault.max_withdrawal_amount, EAboveMaxWithdrawal);

    let request = withdrawal::new(
        &mut vault.id,
        shares,
        owner,
        request_id,
        payout,
        finalizer,
        vault.cooldown_ms,
        vault.fulfillment_window_ms,
        vault.max_withdrawal_amount,
        clock,
    );
    vault.open_request(escrowed);
    events::emit_withdrawal_requested<Asset, Share>(
        vault.id.to_inner(),
        object::id(&request),
        request_id,
        owner,
        payout,
        finalizer,
        escrowed,
        request.eligible_at_ms(),
        request.expires_at_ms(),
        vault.net_assets(),
        vault.total_supply(),
    );
    request
}

/// Consume the request and return escrow only to its owner.
/// Aborts for another sender; pause does not restrict cancellation.
public(package) fun cancel_withdrawal<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    sender: address,
): Balance<Share> {
    registry.assert_valid_version();
    vault.assert_own_request(&request);
    assert!(sender == request.owner(), ENotRequestOwner);
    vault.close_request_with_event(request)
}

/// Consume the request of any owner and return its escrow, for the Owner's seizure.
/// The caller authorizes it; the request may be expired.
public(package) fun close_seized_request<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
): Balance<Share> {
    registry.assert_valid_version();
    vault.assert_own_request(&request);
    vault.close_request_with_event(request)
}

/// Shared body of cancellation and seizure: close the counters and emit WithdrawalCancelled.
fun close_request_with_event<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    request: WithdrawalRequest<Share>,
): Balance<Share> {
    let (owner, request_id) = (request.owner(), object::id(&request));
    let shares = request.destroy();
    vault.close_request(shares.value());
    events::emit_withdrawal_cancelled<Asset, Share>(
        vault.id.to_inner(),
        request_id,
        owner,
        shares.value(),
        vault.net_assets(),
        vault.total_supply(),
    );
    shares
}

// === Coin vault flows ===

// coin_entry reaches the flows above only through these, which abort for a PAS vault, so that
// its shares never leave PAS accounts as a Coin.

/// Share a new Coin vault.
public(package) fun share_coin_vault<Asset, Share>(vault: Vault<Asset, Share>) {
    vault.assert_coin_vault();
    vault.share();
}

/// Deposit the sender's payment and return the shares as a Coin.
public(package) fun deposit_coin<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    payment: Coin<Asset>,
    min_shares_out: u64,
    ctx: &mut TxContext,
): Coin<Share> {
    vault.assert_coin_vault();
    // A Coin deposit is paid by the sender and returns its shares to the same PTB.
    vault
        .deposit(registry, payment.into_balance(), ctx.sender(), ctx.sender(), min_shares_out)
        .into_coin(ctx)
}

/// Redeem the sender's shares for an asset Coin.
public(package) fun redeem_coin<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Coin<Share>,
    min_assets_out: u64,
    ctx: &mut TxContext,
): Coin<Asset> {
    vault.assert_coin_vault();
    vault
        .redeem(registry, shares.into_balance(), ctx.sender(), ctx.sender(), min_assets_out)
        .into_coin(ctx)
}

/// Escrow the sender's shares in a request.
public(package) fun request_withdrawal_coin<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    shares: Coin<Share>,
    request_id: u64,
    payout: address,
    finalizer: Option<address>,
    clock: &Clock,
    ctx: &TxContext,
): WithdrawalRequest<Share> {
    vault.assert_coin_vault();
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

/// Cancel the sender's request and return its shares as a Coin.
public(package) fun cancel_withdrawal_coin<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    registry: &Registry,
    request: WithdrawalRequest<Share>,
    ctx: &mut TxContext,
): Coin<Share> {
    vault.assert_coin_vault();
    vault.cancel_withdrawal(registry, request, ctx.sender()).into_coin(ctx)
}

// === Reads and previews ===

/// Return max(0, idle + deployed AUM - collectable fees) in asset base units.
/// Like every read that applies the pricing rules, it aborts through a retired version, so
/// that code linked to a retired package gets no value instead of one computed by old rules.
public fun total_assets<Asset, Share>(vault: &Vault<Asset, Share>, registry: &Registry): u128 {
    registry.assert_valid_version();
    vault.net_assets()
}

/// Return minted share supply, including shares escrowed in pending requests.
public fun total_supply<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.borrow_treasury_cap().total_supply()
}

/// Return the TreasuryCap object ID for lookup; aborts if the required field is missing.
public fun treasury_cap_id<Asset, Share>(vault: &Vault<Asset, Share>): ID {
    object::id(vault.borrow_treasury_cap())
}

/// Return the MetadataCap object ID for lookup; aborts if the required field is missing.
public fun metadata_cap_id<Asset, Share>(vault: &Vault<Asset, Share>): ID {
    object::id(vault.borrow_metadata_cap())
}

/// Return the current share price in asset base units per 10^decimals shares.
/// Aborts through a retired version.
public fun share_price<Asset, Share>(vault: &Vault<Asset, Share>, registry: &Registry): u128 {
    registry.assert_valid_version();
    share_math::share_price(vault.net_assets(), vault.total_supply(), vault.decimals)
}

/// Return the tracked idle capital in asset base units.
public fun idle_assets<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.idle.value()
}

/// Return the deployed AUM in asset base units: the Operator's last report, plus capital sent to subaccounts and less capital returned since.
public fun deployed_aum<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.deployed_aum
}

/// Return the unpaid management and instant-redemption fees, in asset base units.
public fun total_collectable_fees<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.total_collectable_fees
}

/// Return the decimals shared by the asset and share currencies.
public fun decimals<Asset, Share>(vault: &Vault<Asset, Share>): u8 {
    vault.decimals
}

/// Return whether the vault is paused.
public fun paused<Asset, Share>(vault: &Vault<Asset, Share>): bool {
    vault.paused
}

/// Return whether the withdrawal queue is attached; while it is, instant redemption is off.
public fun queue_attached<Asset, Share>(vault: &Vault<Asset, Share>): bool {
    vault.queue_attached
}

/// Return the vault role assignments.
public fun roles<Asset, Share>(vault: &Vault<Asset, Share>): &Roles {
    &vault.roles
}

/// Return the fee rates, recipients and watermark state.
public fun fee_state<Asset, Share>(vault: &Vault<Asset, Share>): &FeeState {
    &vault.fee_state
}

/// Return the smallest deposit accepted, in asset base units.
public fun min_deposit<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.min_deposit
}

/// Return the most total assets a deposit may bring the vault to, in asset base units.
public fun deposit_cap<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.deposit_cap
}

/// Return the largest single deposit, in asset base units.
public fun max_deposit_amount<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.max_deposit_amount
}

/// Return the largest single withdrawal before fees, in asset base units.
/// A queued request may use the larger cap stamped at its creation.
public fun max_withdrawal_amount<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.max_withdrawal_amount
}

/// Return the bounds on Operator AUM reports and their window state.
public fun aum_limits<Asset, Share>(vault: &Vault<Asset, Share>): &AumLimits {
    &vault.aum_limits
}

/// Return the number of registered subaccounts.
public fun subaccount_count<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.subaccount_count
}

/// Return the cooldown in milliseconds stamped on new withdrawal requests.
public fun cooldown_ms<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.cooldown_ms
}

/// Return the fulfillment window in milliseconds stamped on new withdrawal requests;
/// zero means they never expire.
public fun fulfillment_window_ms<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.fulfillment_window_ms
}

/// Return the number of live withdrawal requests.
public fun pending_requests<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.pending_requests
}

/// Return the share balance escrowed across all live requests for this vault.
public fun pending_shares<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.pending_shares
}

/// Return the delay in milliseconds before a scheduled change can execute.
public fun timelock_delay_ms<Asset, Share>(vault: &Vault<Asset, Share>): u64 {
    vault.timelock_delay_ms
}

/// Return the scheduled management-fee rate in basis points, or None if absent.
public fun pending_management_fee<Asset, Share>(vault: &Vault<Asset, Share>): Option<u64> {
    vault.id.pending_change(MgmtFeeKey())
}

/// Return the scheduled change's Unix execution time in milliseconds, or None if absent.
public fun management_fee_ready_at_ms<Asset, Share>(vault: &Vault<Asset, Share>): Option<u64> {
    vault.id.change_ready_at_ms<_, u64>(MgmtFeeKey())
}

/// Return the Unix time in milliseconds from which the scheduled change can no longer be
/// executed, or None if absent.
public fun management_fee_expires_at_ms<Asset, Share>(vault: &Vault<Asset, Share>): Option<u64> {
    vault.id.change_expires_at_ms<_, u64>(MgmtFeeKey())
}

/// Return whether `addr` is a registered subaccount.
public fun is_subaccount<Asset, Share>(vault: &Vault<Asset, Share>, addr: address): bool {
    vault.subaccounts.contains(addr)
}

/// Preview shares minted for an asset amount using the current ledger. Limits are not checked.
/// Aborts through a retired version.
/// Pending: the final frontend/keeper query API.
public fun preview_deposit<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    assets: u64,
): u64 {
    registry.assert_valid_version();
    vault.shares_for(assets)
}

/// Return current gross and net asset estimates; queued gross equals net.
/// Aborts through a retired version.
public fun preview_redemption<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    shares: u64,
    is_instant: bool,
): (u64, u64) {
    registry.assert_valid_version();
    let gross = vault.assets_for(shares);
    let fee = if (is_instant) vault.instant_fee(gross) else 0;
    (gross, gross - fee)
}

// === Capability access ===

/// Borrow the required TreasuryCap dynamic object field for internal supply reads.
fun borrow_treasury_cap<Asset, Share>(vault: &Vault<Asset, Share>): &TreasuryCap<Share> {
    vault.id.borrow(TreasuryCapKey())
}

/// Borrow the required TreasuryCap dynamic object field for internal minting and burning.
fun borrow_treasury_cap_mut<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
): &mut TreasuryCap<Share> {
    vault.id.borrow_mut(TreasuryCapKey())
}

/// Keep MetadataCap authorization internal, including immutable references.
fun borrow_metadata_cap<Asset, Share>(vault: &Vault<Asset, Share>): &MetadataCap<Share> {
    vault.id.borrow(MetadataCapKey())
}

/// Whether the TreasuryCap field is attached, as it is from creation on. The specs take it
/// as a precondition, because reading the supply aborts without it.
#[test_only]
public fun has_treasury_cap<Asset, Share>(vault: &Vault<Asset, Share>): bool {
    dof::exists_with_type<TreasuryCapKey, TreasuryCap<Share>>(&vault.id, TreasuryCapKey())
}

/// Attach the PAS PolicyCap, which marks the vault as a PAS vault.
public(package) fun attach_policy_cap<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    policy_cap: PolicyCap<Balance<Share>>,
) {
    vault.id.add(pas_state::policy_cap_key(), policy_cap);
}

/// Whether the vault was created with a PAS policy.
public(package) fun is_pas<Asset, Share>(vault: &Vault<Asset, Share>): bool {
    dof::exists(&vault.id, pas_state::policy_cap_key())
}

/// The address's allocation, or a zero allocation when it has none.
public(package) fun allocation<Asset, Share>(
    vault: &Vault<Asset, Share>,
    addr: address,
): Allocation {
    let key = pas_state::allocation_key(addr);
    if (df::exists(&vault.id, key)) *df::borrow(&vault.id, key) else pas_state::new_allocation(0, 0)
}

public(package) fun has_allocation<Asset, Share>(vault: &Vault<Asset, Share>, addr: address): bool {
    df::exists(&vault.id, pas_state::allocation_key(addr))
}

/// Store the address's allocation, replacing any earlier one.
public(package) fun set_allocation<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    addr: address,
    allocation: Allocation,
) {
    let key = pas_state::allocation_key(addr);
    if (df::exists(&vault.id, key)) {
        *df::borrow_mut(&mut vault.id, key) = allocation;
    } else {
        df::add(&mut vault.id, key, allocation);
    }
}

/// Lower the deposited assets of an address that has an allocation in a PAS vault, stopping at
/// zero. An address without an entry gets none, so a withdrawal never creates one.
fun release_allocation<Asset, Share>(vault: &mut Vault<Asset, Share>, addr: address, assets: u64) {
    if (vault.is_pas() && vault.has_allocation(addr)) {
        let mut allocation = vault.allocation(addr);
        allocation.record_withdrawal(assets);
        vault.set_allocation(addr, allocation);
    }
}

/// Whether the address has an allocation above zero basis points.
public(package) fun is_listed<Asset, Share>(vault: &Vault<Asset, Share>, addr: address): bool {
    vault.allocation(addr).is_listed()
}

/// Aborts unless the address is listed, with the one error every PAS path reports for it.
public(package) fun assert_listed<Asset, Share>(vault: &Vault<Asset, Share>, addr: address) {
    assert!(vault.is_listed(addr), ENotListed);
}

// === Private helpers ===

fun assert_cooldown(cooldown_ms: u64) {
    assert!(cooldown_ms <= MAX_COOLDOWN_MS, ECooldownTooLong);
}

/// Zero means a request never expires.
fun assert_fulfillment_window(window_ms: u64) {
    assert!(window_ms <= MAX_FULFILLMENT_WINDOW_MS, EFulfillmentWindowTooLong);
}

fun assert_timelock_delay(delay_ms: u64) {
    assert!(delay_ms <= MAX_TIMELOCK_DELAY_MS, ETimelockDelayTooLong);
}

/// A cap of zero would refuse every deposit or every withdrawal.
fun assert_transaction_limits(max_deposit_amount: u64, max_withdrawal_amount: u64) {
    assert!(max_deposit_amount > 0 && max_withdrawal_amount > 0, EZeroTransactionLimit);
}

/// Fees sent to the vault's or the Registry's address would land outside every ledger.
fun assert_fee_recipients<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    recipients: &vector<Collector>,
) {
    let (vault_address, registry_address) = (vault.id.to_address(), object::id_address(registry));
    assert!(
        !recipients.contains_address(vault_address) &&
        !recipients.contains_address(registry_address),
        EInvalidFeeRecipient,
    );
}

fun assert_coin_vault<Asset, Share>(vault: &Vault<Asset, Share>) {
    assert!(!vault.is_pas(), EPasVault);
}

/// One vault exists per share type, so a request of this share type is this vault's. The ID
/// is compared all the same, so that the rule does not rest on that alone.
fun assert_own_request<Asset, Share>(
    vault: &Vault<Asset, Share>,
    request: &WithdrawalRequest<Share>,
) {
    assert!(request.vault_id() == vault.id.to_inner(), EWrongVault);
}

/// max(0, idle + deployed AUM - collectable fees), for use inside the package.
fun net_assets<Asset, Share>(vault: &Vault<Asset, Share>): u128 {
    share_math::total_assets(vault.idle.value(), vault.deployed_aum, vault.total_collectable_fees)
}

/// Convert assets to shares on the current ledger.
fun shares_for<Asset, Share>(vault: &Vault<Asset, Share>, assets: u64): u64 {
    share_math::shares_for_deposit(assets, vault.total_supply(), vault.net_assets())
}

/// Convert shares to gross assets on the current ledger.
fun assets_for<Asset, Share>(vault: &Vault<Asset, Share>, shares: u64): u64 {
    share_math::assets_for_redemption(shares, vault.total_supply(), vault.net_assets())
}

/// Whether idle and deployed capital together cover the collectable fees.
fun covers_collectable_fees<Asset, Share>(vault: &Vault<Asset, Share>): bool {
    let gross = (vault.idle.value() as u128) + (vault.deployed_aum as u128);
    (vault.total_collectable_fees as u128) <= gross
}

fun instant_fee<Asset, Share>(vault: &Vault<Asset, Share>, gross: u64): u64 {
    fees::instant_redemption_fee(gross, vault.fee_state.instant_redemption_fee_bps())
}

/// The request owner may always finalize; a named finalizer excludes everyone else.
fun may_finalize<Share>(request: &WithdrawalRequest<Share>, sender: address): bool {
    let finalizer = request.finalizer();
    sender == request.owner() || finalizer.is_none() || finalizer.contains(&sender)
}

/// Count a new request. Both queue counters are computed before either is written.
fun open_request<Asset, Share>(vault: &mut Vault<Asset, Share>, shares: u64) {
    let (requests, escrowed) = (vault.pending_requests + 1, vault.pending_shares + shares);
    vault.pending_requests = requests;
    vault.pending_shares = escrowed;
}

/// Remove a finalized or cancelled request from both queue counters.
fun close_request<Asset, Share>(vault: &mut Vault<Asset, Share>, shares: u64) {
    let (requests, escrowed) = (vault.pending_requests - 1, vault.pending_shares - shares);
    vault.pending_requests = requests;
    vault.pending_shares = escrowed;
}

/// Shared body of the Owner and Operator expedition entry points.
fun expedite<Asset, Share>(
    vault: &Vault<Asset, Share>,
    registry: &Registry,
    request: &mut WithdrawalRequest<Share>,
    clock: &Clock,
) {
    registry.assert_valid_version();
    vault.assert_own_request(request);
    let now_ms = clock.timestamp_ms();
    request.expedite(now_ms).do!(|previous_eligible_at_ms| {
        events::emit_withdrawal_expedited<Asset, Share>(
            vault.id.to_inner(),
            object::id(request),
            request.owner(),
            previous_eligible_at_ms,
            now_ms,
        );
    });
}

/// Charge the management fee accrued on current NAV since the last charge and credit
/// it to the collectable pool.
fun accrue_management_fee<Asset, Share>(vault: &mut Vault<Asset, Share>, clock: &Clock) {
    let (nav, now_ms) = (vault.net_assets(), clock.timestamp_ms());
    let fee = vault.fee_state.accrue_management_fee(nav, now_ms);
    // Below one unit the charge only adds to the carried remainder: no holder sees a change.
    if (fee == 0) return;
    vault.total_collectable_fees = vault.total_collectable_fees + fee;
    events::emit_management_fee_charged<Asset, Share>(
        vault.id.to_inner(),
        fee,
        now_ms,
        vault.net_assets(),
        vault.total_supply(),
    );
}

/// Send each recipient its payout from idle capital, to the recipient's address balance.
/// A payout of zero sends nothing.
fun pay_from_idle<Asset, Share>(
    vault: &mut Vault<Asset, Share>,
    recipients: vector<Collector>,
    payouts: vector<u64>,
) {
    recipients.zip_do!(payouts, |recipient, payout| {
        if (payout > 0) vault.idle.split(payout).send_funds(recipient.addr());
    });
}
