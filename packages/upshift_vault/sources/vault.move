/// Defines single-asset vault state shared by Coin and PAS shares.
/// Provides accounting, governance, capital movement and queue interfaces.

#[allow(unused_field)]
module upshift_vault::vault;

use pas::policy::PolicyCap;
use std::string::String;
use sui::{
    balance::Balance,
    clock::Clock,
    coin::{Coin, TreasuryCap},
    coin_registry::{Currency, MetadataCap},
    table::Table
};
use upshift_vault::{
    auth::Auth,
    fees::{Collector, FeeConfig, FeeState},
    registry::Registry,
    roles::{Roles, OwnerRole, OperatorRole, VaultCreatorRole},
    withdrawal::WithdrawalRequest
};

/// Registry derivation key allowing one vault per share type.
public struct VaultKey<phantom Share>() has copy, drop, store;
/// Dynamic object field key for the vault's share minting capability.
public struct TreasuryCapKey() has copy, drop, store;
/// Dynamic object field key for the vault's share metadata capability.
public struct MetadataCapKey() has copy, drop, store;
/// Dynamic-field key for the pending management-fee rate in basis points.
public struct MgmtFeeKey() has copy, drop, store;

/// Share representation fixed at creation; PAS wraps the vault's PolicyCap.
public enum ShareMode<phantom Share> has store {
    Coin,
    Pas { policy_cap: PolicyCap<Balance<Share>> },
}

/// Creation inputs; amounts use asset base units and durations use milliseconds.
/// Pending: final configuration and activation authority.
public struct VaultConfig has copy, drop, store {
    owner: address,
    operators: vector<address>,
    /// Immutable virtual offset; a power of ten from 1,000 through 1,000,000.
    share_offset: u64,
    min_deposit: u64,
    deposit_cap: u64,
    max_deposit_amount: u64,
    max_withdrawal_amount: u64,
    aum_increase_limit_bps: u64,
    aum_decrease_limit_bps: u64,
    allow_list_enabled: bool,
    allowed_addresses: vector<address>,
    cooldown_ms: u64,
    fulfillment_window_ms: u64,
    timelock_delay_ms: u64,
    fees: FeeConfig,
}

/// Shared single-asset ledger owning share capabilities as dynamic object fields.
/// Only the vault mints or burns shares; queued escrow remains in total supply.
public struct Vault<phantom Asset, phantom Share> has key {
    id: UID,
    roles: Roles,
    mode: ShareMode<Share>,
    /// Immutable virtual offset; a power of ten from 1,000 through 1,000,000.
    share_offset: u64,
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
    aum_increase_limit_bps: u64,
    aum_decrease_limit_bps: u64,
    paused: bool,
    allow_list_enabled: bool,
    allow_list: Table<address, bool>,
    /// Membership only. Pending: separate principal and per-subaccount AUM accounting.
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

/// Construct vault creation inputs; validation occurs when the vault is created.
public fun new_config(
    _owner: address,
    _operators: vector<address>,
    _share_offset: u64,
    _min_deposit: u64,
    _deposit_cap: u64,
    _max_deposit_amount: u64,
    _max_withdrawal_amount: u64,
    _aum_increase_limit_bps: u64,
    _aum_decrease_limit_bps: u64,
    _allow_list_enabled: bool,
    _allowed_addresses: vector<address>,
    _cooldown_ms: u64,
    _fulfillment_window_ms: u64,
    _timelock_delay_ms: u64,
    _fees: FeeConfig,
): VaultConfig {
    abort
}

/// Create a derived Coin vault and attach both share capabilities as dynamic object fields.
/// Aborts for nonzero supply, mismatched decimals or an invalid immutable offset.
/// Pending: creation authority and activation prerequisites.
public(package) fun new_coin<Asset, Share>(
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

/// Create a derived PAS vault with share capabilities attached as dynamic object fields.
/// Wrap the PAS PolicyCap in ShareMode.
/// Aborts for nonzero supply, mismatched decimals or an invalid immutable offset.
/// Pending: creation authority, activation and PAS policy/recovery settings.
public(package) fun new_pas<Asset, Share>(
    _registry: &mut Registry,
    _treasury_cap: TreasuryCap<Share>,
    _metadata_cap: MetadataCap<Share>,
    _asset_currency: &Currency<Asset>,
    _share_currency: &Currency<Share>,
    _policy_cap: PolicyCap<Balance<Share>>,
    _auth: &Auth<Registry, VaultCreatorRole>,
    _config: VaultConfig,
    _clock: &Clock,
    _ctx: &mut TxContext,
): Vault<Asset, Share> {
    abort
}

/// Share a new vault internally after entry-layer mode and Policy checks.
/// Both required capability fields must already be attached.
public(package) fun share<Asset, Share>(_vault: Vault<Asset, Share>) {
    abort
}

/// Derive a vault address from the Registry ID and share type without creating it.
#[allow(unused_type_parameter)]
public fun derive_address<Share>(_registry: &Registry): address {
    abort
}

/// Issue vault-scoped authorization; aborts for a blocked version or missing sender role.
public fun auth<Asset, Share, Role: drop>(
    _vault: &Vault<Asset, Share>,
    _registry: &Registry,
    _ctx: &TxContext,
): Auth<Share, Role> {
    abort
}

public fun grant_operator<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _operator: address,
) {
    abort
}

public fun revoke_operator<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _operator: address,
) {
    abort
}

/// Nominate a successor; the current Owner remains until acceptance within 24 hours.
public fun nominate_owner<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _nominee: address,
    _clock: &Clock,
) {
    abort
}

/// Accept ownership atomically; aborts for a non-nominee sender or expired nomination.
public fun accept_owner<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _clock: &Clock,
    _ctx: &TxContext,
) {
    abort
}

/// Block deposits, instant redemptions, new requests and finalization.
/// Cancellation, P2P transfers and authorized administration remain available.
public fun pause<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    abort
}

/// Resume user operations under their ordinary permissioning and limit checks.
public fun unpause<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    abort
}

/// Set user-operation permissioning; Coin mode rejects enabling the allow-list.
/// Pending: whether PAS permits switching permissioning after creation.
public fun set_allow_list_mode<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _enabled: bool,
) {
    abort
}

/// Update per-vault user membership; existing requests recheck it at finalization.
public fun set_allowed<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _addr: address,
    _allowed: bool,
) {
    abort
}

/// Set vault-wide deposit and per-transaction deposit/withdrawal caps in asset base units.
/// Existing requests use the current withdrawal cap at finalization.
public fun update_limits<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _deposit_cap: u64,
    _max_deposit_amount: u64,
    _max_withdrawal_amount: u64,
) {
    abort
}

/// Set the minimum deposit in asset base units; the first deposit also requires 100 * offset.
public fun set_min_deposit<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _amount: u64,
) {
    abort
}

/// Set per-report AUM bounds in basis points; each must be at most 10,000.
/// Pending: default bounds, cumulative limits and paused-report direction rules.
public fun set_aum_limits<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _increase_bps: u64,
    _decrease_bps: u64,
) {
    abort
}

/// Set the cooldown in milliseconds for new requests; existing timing stays fixed.
public fun set_cooldown<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _cooldown_ms: u64,
) {
    abort
}

/// Set the fulfillment window in milliseconds for new requests; existing timing stays fixed.
public fun set_fulfillment_window<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _window_ms: u64,
) {
    abort
}

/// Enable queued withdrawal requests in place of instant redemption.
/// Pending: lifecycle authority and activation rules.
public fun attach_withdrawal_queue<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    abort
}

/// Detach the queue for new requests; preserve existing finalize/cancel paths.
/// Pending: lifecycle authority and activation rules.
public fun release_vault<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    abort
}

/// Update share name, description and icon URL; symbol and decimals remain immutable.
public fun update_metadata<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _currency: &mut Currency<Share>,
    _auth: &Auth<Share, OwnerRole>,
    _name: String,
    _description: String,
    _icon_url: String,
) {
    abort
}

/// Register an approved capital destination.
/// Pending: separate principal/AUM state and any additional capital-return permission.
public fun register_subaccount<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _subaccount: address,
) {
    abort
}

/// Remove a registered capital destination.
/// Pending: outstanding-principal checks and per-subaccount accounting.
public fun deregister_subaccount<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _subaccount: address,
) {
    abort
}

/// Move idle capital to a registered subaccount, increasing deployed AUM.
/// Aborts for an unregistered destination or insufficient idle capital; NAV is unchanged.
public fun operator_withdraw<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OperatorRole>,
    _subaccount: address,
    _amount: u64,
    _ctx: &mut TxContext,
) {
    abort
}

/// Return registered subaccount capital to idle, reducing aggregate deployed AUM.
/// Aborts if the return exceeds vault-wide deployed AUM; update AUM first.
public fun operator_deposit<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _payment: Coin<Asset>,
    _auth: &Auth<Share, OperatorRole>,
    _subaccount: address,
    _ctx: &mut TxContext,
) {
    abort
}

/// Replace aggregate deployed AUM; aborts outside the per-report bounds.
/// Pending: cumulative limits, zero-baseline handling and reports while paused.
public fun operator_update_aum<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OperatorRole>,
    _new_deployed_aum: u64,
    _clock: &Clock,
) {
    abort
}

/// Accrue management fees into the collectable pool; anyone may call.
public fun charge_management_fee<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _clock: &Clock,
) {
    abort
}

/// Crystallize performance fees and pay recipients from idle capital.
/// Aborts before the watermark window, without a gain or with insufficient liquidity.
/// Pending: Operator-only versus permissionless caller authorization.
public fun charge_performance_fees<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OperatorRole>,
    _clock: &Clock,
    _ctx: &mut TxContext,
) {
    abort
}

/// Distribute collectable fees; anyone may call, and rounding dust stays in the pool.
/// Aborts without collectors or sufficient idle capital.
public fun collect_fees<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _ctx: &mut TxContext,
) {
    abort
}

/// Schedule a management-fee rate in basis points using the current timelock delay.
public fun schedule_management_fee_change<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _new_rate_bps: u64,
    _clock: &Clock,
) {
    abort
}

/// Apply a ready management-fee change after accruing at the old rate.
/// Aborts if no change is scheduled or its timelock has not elapsed.
public fun execute_management_fee_change<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _clock: &Clock,
) {
    abort
}

/// Remove the scheduled management-fee change without applying its rate.
public fun cancel_management_fee_change<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
) {
    abort
}

/// Update the performance-fee rate in millionths without a timelock.
public fun update_performance_fee<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _new_rate: u64,
) {
    abort
}

/// Update the instant-redemption rate in basis points without a timelock.
public fun update_instant_redemption_fee<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _new_rate_bps: u64,
) {
    abort
}

/// Replace collectable-fee recipients; percentages must total 1,000,000.
public fun update_fee_collectors<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _collectors: vector<Collector>,
) {
    abort
}

/// Replace performance-fee recipients; percentages must total 1,000,000.
public fun update_performance_fee_collectors<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _auth: &Auth<Share, OwnerRole>,
    _collectors: vector<Collector>,
) {
    abort
}

/// Burn escrow, consume the request and send the current gross payout without a fee.
/// Aborts if paused, outside the request window, unauthorized or underfunded.
/// Recheck owner/payout permissioning and the current gross withdrawal cap.
public fun finalize_withdrawal<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _request: WithdrawalRequest<Share>,
    _clock: &Clock,
    _ctx: &mut TxContext,
) {
    abort
}

/// Mint shares for a Balance using current NAV and supply.
/// Aborts for pause, payer/receiver permissioning, deposit-limit or minimum-output failure.
public(package) fun deposit<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _payment: Balance<Asset>,
    _payer: address,
    _receiver: address,
    _min_shares_out: u64,
    _clock: &Clock,
): Balance<Share> {
    abort
}

/// Burn shares for a net Balance; credit the instant fee to the collectable pool.
/// Aborts for pause, an attached queue, permissioning, gross-cap, liquidity or output failure.
public(package) fun redeem<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _shares: Balance<Share>,
    _holder: address,
    _recipient: address,
    _min_assets_out: u64,
    _clock: &Clock,
): Balance<Asset> {
    abort
}

/// Escrow shares at the current gross-cap check without reserving liquidity or fixing price.
/// Aborts for pause, no queue or owner/payout permissioning failure.
public(package) fun request_withdrawal<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _shares: Balance<Share>,
    _owner: address,
    _request_id: u64,
    _payout: address,
    _finalizer: Option<address>,
    _clock: &Clock,
): WithdrawalRequest<Share> {
    abort
}

/// Consume the request and return escrow only to its owner.
/// Aborts for another sender; pause and allow-list checks do not restrict cancellation.
public(package) fun cancel_withdrawal<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
    _registry: &Registry,
    _request: WithdrawalRequest<Share>,
    _sender: address,
): Balance<Share> {
    abort
}

/// Check sender and recipient when permissioning is enabled; vault pause does not block P2P.
/// Aborts for a blocked version or missing required membership; roles provide no bypass.
public(package) fun assert_transfer_allowed<Asset, Share>(
    _vault: &Vault<Asset, Share>,
    _registry: &Registry,
    _sender: address,
    _recipient: address,
) {
    abort
}

/// Check holder and recipient when permissioning is enabled.
/// Aborts for a blocked version or missing required membership; roles provide no bypass.
public(package) fun assert_unlock_allowed<Asset, Share>(
    _vault: &Vault<Asset, Share>,
    _registry: &Registry,
    _holder: address,
    _recipient: address,
) {
    abort
}

/// Return max(0, idle + deployed AUM - collectable fees) in asset base units.
public fun total_assets<Asset, Share>(_vault: &Vault<Asset, Share>): u128 {
    abort
}

/// Return minted share supply, including shares escrowed in pending requests.
public fun total_supply<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

/// Return the TreasuryCap object ID for lookup; aborts if the required field is missing.
public fun treasury_cap_id<Asset, Share>(_vault: &Vault<Asset, Share>): ID {
    abort
}

/// Return the MetadataCap object ID for lookup; aborts if the required field is missing.
public fun metadata_cap_id<Asset, Share>(_vault: &Vault<Asset, Share>): ID {
    abort
}

/// Return the current share price in asset base units per 10^decimals shares.
public fun share_price<Asset, Share>(_vault: &Vault<Asset, Share>): u128 {
    abort
}

public fun idle_assets<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun deployed_aum<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun total_collectable_fees<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun share_offset<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun decimals<Asset, Share>(_vault: &Vault<Asset, Share>): u8 {
    abort
}

public fun is_pas<Asset, Share>(_vault: &Vault<Asset, Share>): bool {
    abort
}

public fun paused<Asset, Share>(_vault: &Vault<Asset, Share>): bool {
    abort
}

public fun queue_attached<Asset, Share>(_vault: &Vault<Asset, Share>): bool {
    abort
}

public fun allow_list_enabled<Asset, Share>(_vault: &Vault<Asset, Share>): bool {
    abort
}

public fun roles<Asset, Share>(_vault: &Vault<Asset, Share>): &Roles {
    abort
}

public fun fee_state<Asset, Share>(_vault: &Vault<Asset, Share>): &FeeState {
    abort
}

public fun min_deposit<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun deposit_cap<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun max_deposit_amount<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun max_withdrawal_amount<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun aum_increase_limit_bps<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun aum_decrease_limit_bps<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun subaccount_count<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun cooldown_ms<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun fulfillment_window_ms<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun pending_requests<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

/// Return the share balance escrowed across all live requests for this vault.
public fun pending_shares<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

public fun timelock_delay_ms<Asset, Share>(_vault: &Vault<Asset, Share>): u64 {
    abort
}

/// Return the scheduled management-fee rate in basis points, or None if absent.
public fun pending_management_fee<Asset, Share>(_vault: &Vault<Asset, Share>): Option<u64> {
    abort
}

/// Return the scheduled change's Unix execution time in milliseconds, or None if absent.
public fun management_fee_ready_at_ms<Asset, Share>(_vault: &Vault<Asset, Share>): Option<u64> {
    abort
}

/// Check current allow-list membership; membership and the enabled flag are separate state.
public fun is_allowed<Asset, Share>(_vault: &Vault<Asset, Share>, _addr: address): bool {
    abort
}

public fun is_subaccount<Asset, Share>(_vault: &Vault<Asset, Share>, _addr: address): bool {
    abort
}

/// Preview shares minted for an asset amount using the current ledger.
/// Pending: the final frontend/keeper query API.
public fun preview_deposit<Asset, Share>(_vault: &Vault<Asset, Share>, _assets: u64): u64 {
    abort
}

/// Return current gross and net asset estimates; queued gross equals net.
/// Pending: the final frontend/keeper query API.
public fun preview_redemption<Asset, Share>(
    _vault: &Vault<Asset, Share>,
    _shares: u64,
    _is_instant: bool,
): (u64, u64) {
    abort
}

/// Borrow the required TreasuryCap dynamic object field for internal supply reads.
#[allow(unused_function)]
fun borrow_treasury_cap<Asset, Share>(_vault: &Vault<Asset, Share>): &TreasuryCap<Share> {
    abort
}

/// Borrow the required TreasuryCap dynamic object field for internal minting and burning.
#[allow(unused_function)]
fun borrow_treasury_cap_mut<Asset, Share>(
    _vault: &mut Vault<Asset, Share>,
): &mut TreasuryCap<Share> {
    abort
}

/// Keep MetadataCap authorization internal, including immutable references.
#[allow(unused_function)]
fun borrow_metadata_cap<Asset, Share>(_vault: &Vault<Asset, Share>): &MetadataCap<Share> {
    abort
}
