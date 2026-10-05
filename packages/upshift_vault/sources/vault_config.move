/// Defines the creation inputs shared by Coin and PAS vaults.
/// Provides a public constructor and package-only reads for vault initialization.
#[allow(unused_field)]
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

// === Vault initialization inputs ===

public(package) fun owner(_config: &VaultConfig): address {
    abort
}

public(package) fun operators(_config: &VaultConfig): &vector<address> {
    abort
}

public(package) fun share_offset(_config: &VaultConfig): u64 {
    abort
}

public(package) fun min_deposit(_config: &VaultConfig): u64 {
    abort
}

public(package) fun deposit_cap(_config: &VaultConfig): u64 {
    abort
}

public(package) fun max_deposit_amount(_config: &VaultConfig): u64 {
    abort
}

public(package) fun max_withdrawal_amount(_config: &VaultConfig): u64 {
    abort
}

public(package) fun aum_increase_limit_bps(_config: &VaultConfig): u64 {
    abort
}

public(package) fun aum_decrease_limit_bps(_config: &VaultConfig): u64 {
    abort
}

public(package) fun allow_list_enabled(_config: &VaultConfig): bool {
    abort
}

public(package) fun allowed_addresses(_config: &VaultConfig): &vector<address> {
    abort
}

public(package) fun cooldown_ms(_config: &VaultConfig): u64 {
    abort
}

public(package) fun fulfillment_window_ms(_config: &VaultConfig): u64 {
    abort
}

public(package) fun timelock_delay_ms(_config: &VaultConfig): u64 {
    abort
}

public(package) fun fees(_config: &VaultConfig): &FeeConfig {
    abort
}
