// SPDX-License-Identifier: BUSL-1.1

/// Defines vault and protocol events for indexing and reconciliation.
/// Money events carry post-operation NAV and minted supply, including queued shares.
/// Amounts use asset/share base units; request_id is the request object ID.
module upshift_vault::events;

use std::{string::String, type_name::TypeName};
use sui::event;

/// `receiver` is the address the shares are issued to. A Coin deposit names the sender as both
/// payer and receiver, though its share Coin goes back to the transaction, which may send it on.
public struct Deposited<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    payer: address,
    receiver: address,
    assets: u64,
    shares: u64,
    total_assets: u128,
    total_supply: u64,
}

/// `recipient` is the address the assets are paid to. A Coin redemption names the sender as both
/// holder and recipient, though its asset Coin goes back to the transaction, which may send it on.
public struct Redeemed<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    holder: address,
    recipient: address,
    shares: u64,
    gross_assets: u64,
    net_assets: u64,
    fee: u64,
    total_assets: u128,
    total_supply: u64,
}

public struct WithdrawalRequested<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    request_id: ID,
    /// Owner-selected numeric ID; with the owner, it derives the request object ID.
    owner_request_id: u64,
    owner: address,
    payout: address,
    finalizer: Option<address>,
    shares: u64,
    eligible_at_ms: u64,
    expires_at_ms: Option<u64>,
    total_assets: u128,
    total_supply: u64,
}

public struct WithdrawalFinalized<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    request_id: ID,
    owner: address,
    payout: address,
    shares: u64,
    assets: u64,
    total_assets: u128,
    total_supply: u64,
}

public struct WithdrawalExpedited<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    request_id: ID,
    owner: address,
    /// Eligibility time the request had before it was brought forward.
    previous_eligible_at_ms: u64,
    eligible_at_ms: u64,
}

public struct WithdrawalCancelled<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    request_id: ID,
    owner: address,
    shares: u64,
    total_assets: u128,
    total_supply: u64,
}

public struct OperatorWithdrew<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    subaccount: address,
    assets: u64,
    deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
}

public struct OperatorDeposited<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    assets: u64,
    deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
}

public struct AumUpdated<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    previous_deployed_aum: u64,
    new_deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
}

public struct ManagementFeeCharged<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    fee: u64,
    charged_at_ms: u64,
    total_assets: u128,
    total_supply: u64,
}

/// Emitted by charge_performance_fees, with the totals after the fee.
public struct PerformanceFeeCharged<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    /// Amount paid to the recipients; the remainder of the split stays with the holders.
    fee: u64,
    high_watermark: u128,
    charged_at_ms: u64,
    total_assets: u128,
    total_supply: u64,
}

/// A deposit into a vault with no shares outstanding put the high watermark back at par.
public struct HighWatermarkReset<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    previous_high_watermark: u128,
    high_watermark: u128,
}

public struct FeesCollected<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    paid: u64,
    remaining: u64,
    total_assets: u128,
    total_supply: u64,
}

public struct ConfigUpdated<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    action: String,
}

public struct Paused<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
}

public struct Unpaused<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
}

public struct SubaccountRegistered<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    subaccount: address,
}

public struct SubaccountDeregistered<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    subaccount: address,
}

public struct OwnerNominated<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    nominee: address,
    expires_at_ms: u64,
}

public struct OwnerNominationCancelled<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    nominee: address,
}

public struct OwnerAccepted<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    previous_owner: address,
    new_owner: address,
}

public struct QueueAttached<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
}

public struct QueueDetached<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
}

/// Emitted after VaultCreated when the vault is created with a PAS policy.
public struct PasVaultCreated<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    policy_id: ID,
}

/// Emitted when the Owner sets an address's allocation in basis points of the deposit cap.
public struct AllocationUpdated<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    addr: address,
    bps: u64,
}

/// Emitted when the Owner overwrites the assets counted as deposited by an address.
public struct DepositedSet<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    addr: address,
    deposited: u64,
}

public struct SharesSeized<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    from: address,
    to: address,
    shares: u64,
    /// The withdrawal request that held the shares, or none for a clawback from an account.
    request_id: Option<ID>,
}

public struct VaultCreated<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    owner: address,
}

public struct ChangeScheduled<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    action: String,
    /// Scheduled value, in the unit of the setting that `action` names.
    value: u64,
    ready_at_ms: u64,
    /// The change can be executed from `ready_at_ms` until just before this time.
    expires_at_ms: u64,
}

public struct ChangeExecuted<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    action: String,
    previous: u64,
    value: u64,
}

public struct ChangeCancelled<phantom Asset, phantom Share> has copy, drop {
    vault_id: ID,
    action: String,
    /// Scheduled value that was removed without being applied.
    value: u64,
}

public struct RoleGranted has copy, drop {
    scope_id: ID,
    role: TypeName,
    addr: address,
}

public struct RoleRevoked has copy, drop {
    scope_id: ID,
    role: TypeName,
    addr: address,
}

/// A ProtocolAdmin proposed `addr`; it holds the role only after `RoleGranted` on acceptance.
public struct ProtocolAdminProposed has copy, drop {
    registry_id: ID,
    addr: address,
}

public struct ProtocolAdminProposalCancelled has copy, drop {
    registry_id: ID,
    addr: address,
}

public struct MinVersionRaised has copy, drop {
    registry_id: ID,
    previous_min_version: u64,
    min_version: u64,
}

public(package) fun emit_deposited<Asset, Share>(
    vault_id: ID,
    payer: address,
    receiver: address,
    assets: u64,
    shares: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(Deposited<Asset, Share> {
        vault_id,
        payer,
        receiver,
        assets,
        shares,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_redeemed<Asset, Share>(
    vault_id: ID,
    holder: address,
    recipient: address,
    shares: u64,
    gross_assets: u64,
    net_assets: u64,
    fee: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(Redeemed<Asset, Share> {
        vault_id,
        holder,
        recipient,
        shares,
        gross_assets,
        net_assets,
        fee,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_withdrawal_requested<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner_request_id: u64,
    owner: address,
    payout: address,
    finalizer: Option<address>,
    shares: u64,
    eligible_at_ms: u64,
    expires_at_ms: Option<u64>,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(WithdrawalRequested<Asset, Share> {
        vault_id,
        request_id,
        owner_request_id,
        owner,
        payout,
        finalizer,
        shares,
        eligible_at_ms,
        expires_at_ms,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_withdrawal_finalized<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner: address,
    payout: address,
    shares: u64,
    assets: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(WithdrawalFinalized<Asset, Share> {
        vault_id,
        request_id,
        owner,
        payout,
        shares,
        assets,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_withdrawal_cancelled<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner: address,
    shares: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(WithdrawalCancelled<Asset, Share> {
        vault_id,
        request_id,
        owner,
        shares,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_withdrawal_expedited<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner: address,
    previous_eligible_at_ms: u64,
    eligible_at_ms: u64,
) {
    event::emit(WithdrawalExpedited<Asset, Share> {
        vault_id,
        request_id,
        owner,
        previous_eligible_at_ms,
        eligible_at_ms,
    });
}

public(package) fun emit_operator_withdrew<Asset, Share>(
    vault_id: ID,
    subaccount: address,
    assets: u64,
    deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(OperatorWithdrew<Asset, Share> {
        vault_id,
        subaccount,
        assets,
        deployed_aum,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_operator_deposited<Asset, Share>(
    vault_id: ID,
    assets: u64,
    deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(OperatorDeposited<Asset, Share> {
        vault_id,
        assets,
        deployed_aum,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_aum_updated<Asset, Share>(
    vault_id: ID,
    previous_deployed_aum: u64,
    new_deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(AumUpdated<Asset, Share> {
        vault_id,
        previous_deployed_aum,
        new_deployed_aum,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_management_fee_charged<Asset, Share>(
    vault_id: ID,
    fee: u64,
    charged_at_ms: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(ManagementFeeCharged<Asset, Share> {
        vault_id,
        fee,
        charged_at_ms,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_performance_fee_charged<Asset, Share>(
    vault_id: ID,
    fee: u64,
    high_watermark: u128,
    charged_at_ms: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(PerformanceFeeCharged<Asset, Share> {
        vault_id,
        fee,
        high_watermark,
        charged_at_ms,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_high_watermark_reset<Asset, Share>(
    vault_id: ID,
    previous_high_watermark: u128,
    high_watermark: u128,
) {
    event::emit(HighWatermarkReset<Asset, Share> {
        vault_id,
        previous_high_watermark,
        high_watermark,
    });
}

public(package) fun emit_fees_collected<Asset, Share>(
    vault_id: ID,
    paid: u64,
    remaining: u64,
    total_assets: u128,
    total_supply: u64,
) {
    event::emit(FeesCollected<Asset, Share> {
        vault_id,
        paid,
        remaining,
        total_assets,
        total_supply,
    });
}

public(package) fun emit_config_updated<Asset, Share>(vault_id: ID, action: String) {
    event::emit(ConfigUpdated<Asset, Share> { vault_id, action });
}

public(package) fun emit_paused<Asset, Share>(vault_id: ID) {
    event::emit(Paused<Asset, Share> { vault_id });
}

public(package) fun emit_unpaused<Asset, Share>(vault_id: ID) {
    event::emit(Unpaused<Asset, Share> { vault_id });
}

public(package) fun emit_subaccount_registered<Asset, Share>(vault_id: ID, subaccount: address) {
    event::emit(SubaccountRegistered<Asset, Share> { vault_id, subaccount });
}

public(package) fun emit_subaccount_deregistered<Asset, Share>(vault_id: ID, subaccount: address) {
    event::emit(SubaccountDeregistered<Asset, Share> { vault_id, subaccount });
}

public(package) fun emit_owner_nominated<Asset, Share>(
    vault_id: ID,
    nominee: address,
    expires_at_ms: u64,
) {
    event::emit(OwnerNominated<Asset, Share> { vault_id, nominee, expires_at_ms });
}

public(package) fun emit_owner_nomination_cancelled<Asset, Share>(vault_id: ID, nominee: address) {
    event::emit(OwnerNominationCancelled<Asset, Share> { vault_id, nominee });
}

public(package) fun emit_owner_accepted<Asset, Share>(
    vault_id: ID,
    previous_owner: address,
    new_owner: address,
) {
    event::emit(OwnerAccepted<Asset, Share> { vault_id, previous_owner, new_owner });
}

public(package) fun emit_queue_attached<Asset, Share>(vault_id: ID) {
    event::emit(QueueAttached<Asset, Share> { vault_id });
}

public(package) fun emit_queue_detached<Asset, Share>(vault_id: ID) {
    event::emit(QueueDetached<Asset, Share> { vault_id });
}

public(package) fun emit_vault_created<Asset, Share>(vault_id: ID, owner: address) {
    event::emit(VaultCreated<Asset, Share> { vault_id, owner });
}

public(package) fun emit_pas_vault_created<Asset, Share>(vault_id: ID, policy_id: ID) {
    event::emit(PasVaultCreated<Asset, Share> { vault_id, policy_id });
}

public(package) fun emit_allocation_updated<Asset, Share>(vault_id: ID, addr: address, bps: u64) {
    event::emit(AllocationUpdated<Asset, Share> { vault_id, addr, bps });
}

public(package) fun emit_deposited_set<Asset, Share>(vault_id: ID, addr: address, deposited: u64) {
    event::emit(DepositedSet<Asset, Share> { vault_id, addr, deposited });
}

public(package) fun emit_shares_seized<Asset, Share>(
    vault_id: ID,
    from: address,
    to: address,
    shares: u64,
    request_id: Option<ID>,
) {
    event::emit(SharesSeized<Asset, Share> { vault_id, from, to, shares, request_id });
}

public(package) fun emit_change_scheduled<Asset, Share>(
    vault_id: ID,
    action: String,
    value: u64,
    ready_at_ms: u64,
    expires_at_ms: u64,
) {
    event::emit(ChangeScheduled<Asset, Share> {
        vault_id,
        action,
        value,
        ready_at_ms,
        expires_at_ms,
    });
}

public(package) fun emit_change_executed<Asset, Share>(
    vault_id: ID,
    action: String,
    previous: u64,
    value: u64,
) {
    event::emit(ChangeExecuted<Asset, Share> { vault_id, action, previous, value });
}

public(package) fun emit_change_cancelled<Asset, Share>(vault_id: ID, action: String, value: u64) {
    event::emit(ChangeCancelled<Asset, Share> { vault_id, action, value });
}

public(package) fun emit_role_granted(scope_id: ID, role: TypeName, addr: address) {
    event::emit(RoleGranted { scope_id, role, addr });
}

public(package) fun emit_role_revoked(scope_id: ID, role: TypeName, addr: address) {
    event::emit(RoleRevoked { scope_id, role, addr });
}

public(package) fun emit_protocol_admin_proposed(registry_id: ID, addr: address) {
    event::emit(ProtocolAdminProposed { registry_id, addr });
}

public(package) fun emit_protocol_admin_proposal_cancelled(registry_id: ID, addr: address) {
    event::emit(ProtocolAdminProposalCancelled { registry_id, addr });
}

public(package) fun emit_min_version_raised(
    registry_id: ID,
    previous_min_version: u64,
    min_version: u64,
) {
    event::emit(MinVersionRaised { registry_id, previous_min_version, min_version });
}

#[test_only]
public fun role_granted_for_testing(scope_id: ID, role: TypeName, addr: address): RoleGranted {
    RoleGranted { scope_id, role, addr }
}

#[test_only]
public fun protocol_admin_proposed_for_testing(
    registry_id: ID,
    addr: address,
): ProtocolAdminProposed {
    ProtocolAdminProposed { registry_id, addr }
}

#[test_only]
public fun protocol_admin_proposal_cancelled_for_testing(
    registry_id: ID,
    addr: address,
): ProtocolAdminProposalCancelled {
    ProtocolAdminProposalCancelled { registry_id, addr }
}

#[test_only]
public fun role_revoked_for_testing(scope_id: ID, role: TypeName, addr: address): RoleRevoked {
    RoleRevoked { scope_id, role, addr }
}

#[test_only]
public fun owner_nominated_for_testing<Asset, Share>(
    vault_id: ID,
    nominee: address,
    expires_at_ms: u64,
): OwnerNominated<Asset, Share> {
    OwnerNominated { vault_id, nominee, expires_at_ms }
}

#[test_only]
public fun owner_nomination_cancelled_for_testing<Asset, Share>(
    vault_id: ID,
    nominee: address,
): OwnerNominationCancelled<Asset, Share> {
    OwnerNominationCancelled { vault_id, nominee }
}

#[test_only]
public fun owner_accepted_for_testing<Asset, Share>(
    vault_id: ID,
    previous_owner: address,
    new_owner: address,
): OwnerAccepted<Asset, Share> {
    OwnerAccepted { vault_id, previous_owner, new_owner }
}

#[test_only]
public fun withdrawal_expedited_for_testing<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner: address,
    previous_eligible_at_ms: u64,
    eligible_at_ms: u64,
): WithdrawalExpedited<Asset, Share> {
    WithdrawalExpedited { vault_id, request_id, owner, previous_eligible_at_ms, eligible_at_ms }
}

#[test_only]
public fun vault_created_for_testing<Asset, Share>(
    vault_id: ID,
    owner: address,
): VaultCreated<Asset, Share> {
    VaultCreated { vault_id, owner }
}

#[test_only]
public fun pas_vault_created_for_testing<Asset, Share>(
    vault_id: ID,
    policy_id: ID,
): PasVaultCreated<Asset, Share> {
    PasVaultCreated { vault_id, policy_id }
}

#[test_only]
public fun allocation_updated_for_testing<Asset, Share>(
    vault_id: ID,
    addr: address,
    bps: u64,
): AllocationUpdated<Asset, Share> {
    AllocationUpdated { vault_id, addr, bps }
}

#[test_only]
public fun deposited_set_for_testing<Asset, Share>(
    vault_id: ID,
    addr: address,
    deposited: u64,
): DepositedSet<Asset, Share> {
    DepositedSet { vault_id, addr, deposited }
}

#[test_only]
public fun shares_seized_for_testing<Asset, Share>(
    vault_id: ID,
    from: address,
    to: address,
    shares: u64,
    request_id: Option<ID>,
): SharesSeized<Asset, Share> {
    SharesSeized { vault_id, from, to, shares, request_id }
}

#[test_only]
public fun deposited_for_testing<Asset, Share>(
    vault_id: ID,
    payer: address,
    receiver: address,
    assets: u64,
    shares: u64,
    total_assets: u128,
    total_supply: u64,
): Deposited<Asset, Share> {
    Deposited { vault_id, payer, receiver, assets, shares, total_assets, total_supply }
}

#[test_only]
public fun redeemed_for_testing<Asset, Share>(
    vault_id: ID,
    holder: address,
    recipient: address,
    shares: u64,
    gross_assets: u64,
    net_assets: u64,
    fee: u64,
    total_assets: u128,
    total_supply: u64,
): Redeemed<Asset, Share> {
    Redeemed {
        vault_id,
        holder,
        recipient,
        shares,
        gross_assets,
        net_assets,
        fee,
        total_assets,
        total_supply,
    }
}

#[test_only]
public fun subaccount_registered_for_testing<Asset, Share>(
    vault_id: ID,
    subaccount: address,
): SubaccountRegistered<Asset, Share> {
    SubaccountRegistered { vault_id, subaccount }
}

#[test_only]
public fun subaccount_deregistered_for_testing<Asset, Share>(
    vault_id: ID,
    subaccount: address,
): SubaccountDeregistered<Asset, Share> {
    SubaccountDeregistered { vault_id, subaccount }
}

#[test_only]
public fun operator_withdrew_for_testing<Asset, Share>(
    vault_id: ID,
    subaccount: address,
    assets: u64,
    deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
): OperatorWithdrew<Asset, Share> {
    OperatorWithdrew {
        vault_id,
        subaccount,
        assets,
        deployed_aum,
        total_assets,
        total_supply,
    }
}

#[test_only]
public fun operator_deposited_for_testing<Asset, Share>(
    vault_id: ID,
    assets: u64,
    deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
): OperatorDeposited<Asset, Share> {
    OperatorDeposited {
        vault_id,
        assets,
        deployed_aum,
        total_assets,
        total_supply,
    }
}

#[test_only]
public fun aum_updated_for_testing<Asset, Share>(
    vault_id: ID,
    previous_deployed_aum: u64,
    new_deployed_aum: u64,
    total_assets: u128,
    total_supply: u64,
): AumUpdated<Asset, Share> {
    AumUpdated { vault_id, previous_deployed_aum, new_deployed_aum, total_assets, total_supply }
}

#[test_only]
public fun management_fee_charged_for_testing<Asset, Share>(
    vault_id: ID,
    fee: u64,
    charged_at_ms: u64,
    total_assets: u128,
    total_supply: u64,
): ManagementFeeCharged<Asset, Share> {
    ManagementFeeCharged { vault_id, fee, charged_at_ms, total_assets, total_supply }
}

#[test_only]
public fun high_watermark_reset_for_testing<Asset, Share>(
    vault_id: ID,
    previous_high_watermark: u128,
    high_watermark: u128,
): HighWatermarkReset<Asset, Share> {
    HighWatermarkReset { vault_id, previous_high_watermark, high_watermark }
}

#[test_only]
public fun performance_fee_charged_for_testing<Asset, Share>(
    vault_id: ID,
    fee: u64,
    high_watermark: u128,
    charged_at_ms: u64,
    total_assets: u128,
    total_supply: u64,
): PerformanceFeeCharged<Asset, Share> {
    PerformanceFeeCharged {
        vault_id,
        fee,
        high_watermark,
        charged_at_ms,
        total_assets,
        total_supply,
    }
}

#[test_only]
public fun fees_collected_for_testing<Asset, Share>(
    vault_id: ID,
    paid: u64,
    remaining: u64,
    total_assets: u128,
    total_supply: u64,
): FeesCollected<Asset, Share> {
    FeesCollected { vault_id, paid, remaining, total_assets, total_supply }
}

#[test_only]
public fun change_scheduled_for_testing<Asset, Share>(
    vault_id: ID,
    action: String,
    value: u64,
    ready_at_ms: u64,
    expires_at_ms: u64,
): ChangeScheduled<Asset, Share> {
    ChangeScheduled { vault_id, action, value, ready_at_ms, expires_at_ms }
}

#[test_only]
public fun change_executed_for_testing<Asset, Share>(
    vault_id: ID,
    action: String,
    previous: u64,
    value: u64,
): ChangeExecuted<Asset, Share> {
    ChangeExecuted { vault_id, action, previous, value }
}

#[test_only]
public fun change_cancelled_for_testing<Asset, Share>(
    vault_id: ID,
    action: String,
    value: u64,
): ChangeCancelled<Asset, Share> {
    ChangeCancelled { vault_id, action, value }
}

#[test_only]
public fun config_updated_for_testing<Asset, Share>(
    vault_id: ID,
    action: String,
): ConfigUpdated<Asset, Share> {
    ConfigUpdated { vault_id, action }
}

#[test_only]
public fun withdrawal_requested_for_testing<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner_request_id: u64,
    owner: address,
    payout: address,
    finalizer: Option<address>,
    shares: u64,
    eligible_at_ms: u64,
    expires_at_ms: Option<u64>,
    total_assets: u128,
    total_supply: u64,
): WithdrawalRequested<Asset, Share> {
    WithdrawalRequested {
        vault_id,
        request_id,
        owner_request_id,
        owner,
        payout,
        finalizer,
        shares,
        eligible_at_ms,
        expires_at_ms,
        total_assets,
        total_supply,
    }
}

#[test_only]
public fun withdrawal_cancelled_for_testing<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner: address,
    shares: u64,
    total_assets: u128,
    total_supply: u64,
): WithdrawalCancelled<Asset, Share> {
    WithdrawalCancelled { vault_id, request_id, owner, shares, total_assets, total_supply }
}

#[test_only]
public fun withdrawal_finalized_for_testing<Asset, Share>(
    vault_id: ID,
    request_id: ID,
    owner: address,
    payout: address,
    shares: u64,
    assets: u64,
    total_assets: u128,
    total_supply: u64,
): WithdrawalFinalized<Asset, Share> {
    WithdrawalFinalized {
        vault_id,
        request_id,
        owner,
        payout,
        shares,
        assets,
        total_assets,
        total_supply,
    }
}
