/// Defines the creation inputs shared by Coin and PAS vaults.
/// Provides a public constructor and package-only reads for vault initialization.
module upshift_vault::vault_params;

use upshift_vault::fees::FeeParams;

/// Creation inputs; amounts use asset base units and durations use milliseconds.
/// The vault copies them into its own state at creation and does not keep this value.
/// Without store, no object can hold it: it lasts only for the creating transaction.
/// Pending: final configuration and activation authority.
public struct VaultParams has copy, drop {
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
    fees: FeeParams,
}

/// Construct vault creation inputs; validation occurs when the vault is created.
public fun new(
    owner: address,
    operators: vector<address>,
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
    fees: FeeParams,
): VaultParams {
    VaultParams {
        owner,
        operators,
        share_offset,
        min_deposit,
        deposit_cap,
        max_deposit_amount,
        max_withdrawal_amount,
        aum_increase_limit_bps,
        aum_decrease_limit_bps,
        allow_list_enabled,
        allowed_addresses,
        cooldown_ms,
        fulfillment_window_ms,
        timelock_delay_ms,
        fees,
    }
}

// === Vault initialization inputs ===

public(package) fun owner(params: &VaultParams): address {
    params.owner
}

public(package) fun operators(params: &VaultParams): &vector<address> {
    &params.operators
}

public(package) fun share_offset(params: &VaultParams): u64 {
    params.share_offset
}

public(package) fun min_deposit(params: &VaultParams): u64 {
    params.min_deposit
}

public(package) fun deposit_cap(params: &VaultParams): u64 {
    params.deposit_cap
}

public(package) fun max_deposit_amount(params: &VaultParams): u64 {
    params.max_deposit_amount
}

public(package) fun max_withdrawal_amount(params: &VaultParams): u64 {
    params.max_withdrawal_amount
}

public(package) fun aum_increase_limit_bps(params: &VaultParams): u64 {
    params.aum_increase_limit_bps
}

public(package) fun aum_decrease_limit_bps(params: &VaultParams): u64 {
    params.aum_decrease_limit_bps
}

public(package) fun allow_list_enabled(params: &VaultParams): bool {
    params.allow_list_enabled
}

public(package) fun allowed_addresses(params: &VaultParams): &vector<address> {
    &params.allowed_addresses
}

public(package) fun cooldown_ms(params: &VaultParams): u64 {
    params.cooldown_ms
}

public(package) fun fulfillment_window_ms(params: &VaultParams): u64 {
    params.fulfillment_window_ms
}

public(package) fun timelock_delay_ms(params: &VaultParams): u64 {
    params.timelock_delay_ms
}

public(package) fun fees(params: &VaultParams): &FeeParams {
    &params.fees
}
