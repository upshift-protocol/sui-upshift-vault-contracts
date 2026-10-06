/// Defines the creation inputs shared by Coin and PAS vaults.
/// Provides a public constructor and package-only reads for vault initialization.
module upshift_vault::vault_config;

use upshift_vault::fees::FeeConfig;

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
    fees: FeeConfig,
): VaultConfig {
    VaultConfig {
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

public(package) fun owner(config: &VaultConfig): address {
    config.owner
}

public(package) fun operators(config: &VaultConfig): &vector<address> {
    &config.operators
}

public(package) fun share_offset(config: &VaultConfig): u64 {
    config.share_offset
}

public(package) fun min_deposit(config: &VaultConfig): u64 {
    config.min_deposit
}

public(package) fun deposit_cap(config: &VaultConfig): u64 {
    config.deposit_cap
}

public(package) fun max_deposit_amount(config: &VaultConfig): u64 {
    config.max_deposit_amount
}

public(package) fun max_withdrawal_amount(config: &VaultConfig): u64 {
    config.max_withdrawal_amount
}

public(package) fun aum_increase_limit_bps(config: &VaultConfig): u64 {
    config.aum_increase_limit_bps
}

public(package) fun aum_decrease_limit_bps(config: &VaultConfig): u64 {
    config.aum_decrease_limit_bps
}

public(package) fun allow_list_enabled(config: &VaultConfig): bool {
    config.allow_list_enabled
}

public(package) fun allowed_addresses(config: &VaultConfig): &vector<address> {
    &config.allowed_addresses
}

public(package) fun cooldown_ms(config: &VaultConfig): u64 {
    config.cooldown_ms
}

public(package) fun fulfillment_window_ms(config: &VaultConfig): u64 {
    config.fulfillment_window_ms
}

public(package) fun timelock_delay_ms(config: &VaultConfig): u64 {
    config.timelock_delay_ms
}

public(package) fun fees(config: &VaultConfig): &FeeConfig {
    &config.fees
}
