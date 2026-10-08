#[test_only]
module upshift_vault::coin_entry_tests;

use std::{u64, unit_test::{assert_eq, destroy}};
use sui::{
    clock::{Self, Clock},
    coin::TreasuryCap,
    coin_registry::{Self, Currency, MetadataCap},
    event,
    test_scenario::{Self as ts, Scenario}
};
use upshift_vault::{
    auth::Auth,
    coin_entry,
    events::{Self, RoleGranted, VaultCreated},
    fees,
    registry::{Self, Registry},
    roles::{Self, OperatorRole, ProtocolAdminRole, VaultCreatorRole},
    vault::{Self, Vault},
    vault_params::{Self, VaultParams},
    versioning
};

/// Publisher of the core package; also holds VaultCreatorRole.
const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const OPERATOR: address = @0xC;
const ALICE: address = @0xD;

const DECIMALS: u8 = 6;
/// Par price for a 6-decimal share.
const PAR: u128 = 1_000_000;
/// Smallest share offset a vault may choose.
const OFFSET: u64 = 1_000;
const MS_PER_DAY: u64 = 86_400_000;
const START_MS: u64 = 1_000;

public struct TEST_ASSET has key { id: UID }
public struct TEST_SHARE has key { id: UID }

/// Creation inputs with readable fields, so a test changes one before building VaultParams.
public struct Config has copy, drop {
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
    instant_redemption_fee_bps: u64,
}

/// Shared state of one test. The Registry stays taken for the whole scenario.
public struct Env {
    scenario: Scenario,
    registry: Registry,
    clock: Clock,
    asset_currency: Currency<TEST_ASSET>,
    share_currency: Currency<TEST_SHARE>,
}

/// No minimum, no caps and no instant fee, so a test sets only the limit it exercises.
fun config(): Config {
    Config {
        owner: OWNER,
        operators: vector[OPERATOR],
        share_offset: OFFSET,
        min_deposit: 0,
        deposit_cap: u64::max_value!(),
        max_deposit_amount: u64::max_value!(),
        max_withdrawal_amount: u64::max_value!(),
        aum_increase_limit_bps: 1_000,
        aum_decrease_limit_bps: 500,
        allow_list_enabled: false,
        allowed_addresses: vector[],
        cooldown_ms: MS_PER_DAY,
        fulfillment_window_ms: 7 * MS_PER_DAY,
        timelock_delay_ms: 2 * MS_PER_DAY,
        instant_redemption_fee_bps: 0,
    }
}

/// 2% management and 20% performance fees with a 30-day window; no recipients yet.
fun build(config: Config): VaultParams {
    vault_params::new(
        config.owner,
        config.operators,
        config.share_offset,
        config.min_deposit,
        config.deposit_cap,
        config.max_deposit_amount,
        config.max_withdrawal_amount,
        config.aum_increase_limit_bps,
        config.aum_decrease_limit_bps,
        config.allow_list_enabled,
        config.allowed_addresses,
        config.cooldown_ms,
        config.fulfillment_window_ms,
        config.timelock_delay_ms,
        fees::new_params(
            200,
            200_000,
            config.instant_redemption_fee_bps,
            30 * MS_PER_DAY,
            vector[],
            vector[],
        ),
    )
}

/// Register both currencies, publish the Registry and make ADMIN a vault creator.
/// Returns the zero-supply share capabilities that creation consumes.
fun setup(asset_decimals: u8): (Env, TreasuryCap<TEST_SHARE>, MetadataCap<TEST_SHARE>) {
    let mut scenario = ts::begin(@0x0);
    let mut coin_registry = coin_registry::create_coin_data_registry_for_testing(scenario.ctx());
    let (asset_init, asset_treasury) = coin_registry::new_currency<TEST_ASSET>(
        &mut coin_registry,
        asset_decimals,
        b"AST".to_string(),
        b"Test Asset".to_string(),
        b"".to_string(),
        b"".to_string(),
        scenario.ctx(),
    );
    let (asset_currency, asset_metadata) = asset_init.finalize_unwrap_for_testing(scenario.ctx());
    let (share_init, treasury) = coin_registry::new_currency<TEST_SHARE>(
        &mut coin_registry,
        DECIMALS,
        b"SHR".to_string(),
        b"Test Share".to_string(),
        b"".to_string(),
        b"".to_string(),
        scenario.ctx(),
    );
    let (share_currency, metadata) = share_init.finalize_unwrap_for_testing(scenario.ctx());
    destroy(coin_registry);
    destroy(asset_treasury);
    destroy(asset_metadata);

    scenario.next_tx(ADMIN);
    registry::init_for_testing(scenario.ctx());
    scenario.next_tx(ADMIN);
    let mut registry = scenario.take_shared<Registry>();
    let admin = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_vault_creator(&admin, ADMIN);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(START_MS);
    // Start creation in its own transaction so that it sees only its own events.
    scenario.next_tx(ADMIN);
    (Env { scenario, registry, clock, asset_currency, share_currency }, treasury, metadata)
}

/// An unshared vault built from `config`, with ALICE as the next sender.
fun setup_vault(config: Config): (Env, Vault<TEST_ASSET, TEST_SHARE>) {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let vault = env.create(treasury, metadata, config);
    env.scenario.next_tx(ALICE);
    (env, vault)
}

fun teardown(env: Env) {
    let Env { scenario, registry, clock, asset_currency, share_currency } = env;
    ts::return_shared(registry);
    clock.destroy_for_testing();
    destroy(asset_currency);
    destroy(share_currency);
    scenario.end();
}

fun create(
    env: &mut Env,
    treasury: TreasuryCap<TEST_SHARE>,
    metadata: MetadataCap<TEST_SHARE>,
    config: Config,
): Vault<TEST_ASSET, TEST_SHARE> {
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    env.create_authorized(&auth, treasury, metadata, config)
}

/// Create with authorization the caller already holds.
fun create_authorized(
    env: &mut Env,
    auth: &Auth<Registry, VaultCreatorRole>,
    treasury: TreasuryCap<TEST_SHARE>,
    metadata: MetadataCap<TEST_SHARE>,
    config: Config,
): Vault<TEST_ASSET, TEST_SHARE> {
    coin_entry::create_vault(
        &mut env.registry,
        treasury,
        metadata,
        &env.asset_currency,
        &env.share_currency,
        auth,
        config.build(),
        &env.clock,
        env.scenario.ctx(),
    )
}

fun create_and_share(
    env: &mut Env,
    treasury: TreasuryCap<TEST_SHARE>,
    metadata: MetadataCap<TEST_SHARE>,
    config: Config,
): ID {
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    coin_entry::create_vault_and_share(
        &mut env.registry,
        treasury,
        metadata,
        &env.asset_currency,
        &env.share_currency,
        &auth,
        config.build(),
        &env.clock,
        env.scenario.ctx(),
    )
}

/// Run creation with `config` in a fresh scenario.
fun create_with(config: Config) {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let vault = env.create(treasury, metadata, config);
    destroy(vault);
    env.teardown();
}

/// Simulate a later package having retired this one.
fun retire_current_version(env: &mut Env) {
    env.registry.set_min_version_for_testing(versioning::breaking_version!() + 1);
}

// === Creation ===

#[test]
fun creation_shares_a_derived_vault_that_holds_both_capabilities() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let treasury_id = object::id(&treasury);
    let metadata_id = object::id(&metadata);
    let vault_id = env.create_and_share(treasury, metadata, config());
    assert_eq!(vault_id.to_address(), vault::derive_address<TEST_SHARE>(&env.registry));
    assert_eq!(
        event::events_by_type<VaultCreated<TEST_ASSET, TEST_SHARE>>(),
        vector[events::vault_created_for_testing(vault_id, OWNER, false, OFFSET)],
    );
    assert_eq!(event::events_by_type<RoleGranted>().length(), 1);

    env.scenario.next_tx(ALICE);
    let vault = env.scenario.take_shared_by_id<Vault<TEST_ASSET, TEST_SHARE>>(vault_id);
    assert_eq!(vault.treasury_cap_id(), treasury_id);
    assert_eq!(vault.metadata_cap_id(), metadata_id);
    ts::return_shared(vault);
    env.teardown();
}

#[test]
fun new_vault_is_empty_at_par_and_keeps_its_creation_inputs() {
    let mut config = config();
    config.min_deposit = 11;
    config.deposit_cap = 12;
    config.max_deposit_amount = 13;
    config.max_withdrawal_amount = 14;
    config.aum_increase_limit_bps = 15;
    config.aum_decrease_limit_bps = 16;
    config.cooldown_ms = 17;
    config.fulfillment_window_ms = 18;
    config.timelock_delay_ms = 19;
    config.instant_redemption_fee_bps = 20;
    let (env, vault) = setup_vault(config);

    assert_eq!(vault.roles().owner(), option::some(OWNER));
    assert!(vault.roles().has_role<OperatorRole>(OPERATOR));
    assert!(!vault.is_pas());
    assert_eq!(vault.share_offset(), OFFSET);
    assert_eq!(vault.decimals(), DECIMALS);

    assert_eq!(vault.idle_assets(), 0);
    assert_eq!(vault.deployed_aum(), 0);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.total_assets(), 0);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.share_price(), PAR);

    assert_eq!(vault.min_deposit(), 11);
    assert_eq!(vault.deposit_cap(), 12);
    assert_eq!(vault.max_deposit_amount(), 13);
    assert_eq!(vault.max_withdrawal_amount(), 14);
    assert_eq!(vault.aum_increase_limit_bps(), 15);
    assert_eq!(vault.aum_decrease_limit_bps(), 16);
    assert_eq!(vault.cooldown_ms(), 17);
    assert_eq!(vault.fulfillment_window_ms(), 18);
    assert_eq!(vault.timelock_delay_ms(), 19);

    assert!(!vault.paused());
    assert!(!vault.queue_attached());
    assert!(!vault.allow_list_enabled());
    assert!(!vault.is_allowed(ALICE));
    assert!(!vault.is_subaccount(ALICE));
    assert_eq!(vault.subaccount_count(), 0);
    assert_eq!(vault.pending_requests(), 0);
    assert_eq!(vault.pending_shares(), 0);

    let fee_state = vault.fee_state();
    assert_eq!(fee_state.management_fee_bps(), 200);
    assert_eq!(fee_state.performance_fee_rate(), 200_000);
    assert_eq!(fee_state.instant_redemption_fee_bps(), 20);
    assert_eq!(fee_state.watermark_window_ms(), 30 * MS_PER_DAY);
    assert_eq!(fee_state.high_watermark(), PAR);
    assert_eq!(fee_state.fees_timestamp_ms(), START_MS);
    assert_eq!(fee_state.watermark_updated_ms(), START_MS);
    destroy(vault);
    env.teardown();
}

#[test]
fun creation_grants_each_listed_operator_once() {
    let mut config = config();
    config.operators = vector[OPERATOR, ALICE, OPERATOR];
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let vault = env.create(treasury, metadata, config);
    assert_eq!(event::events_by_type<RoleGranted>().length(), 2);
    assert!(vault.roles().has_role<OperatorRole>(OPERATOR));
    assert!(vault.roles().has_role<OperatorRole>(ALICE));
    assert!(!vault.roles().has_role<OperatorRole>(OWNER));
    destroy(vault);
    env.teardown();
}

#[test]
fun creation_accepts_an_offset_of_ten_thousand() {
    let mut config = config();
    config.share_offset = 10_000;
    create_with(config);
}

#[test]
fun creation_accepts_an_offset_of_one_hundred_thousand() {
    let mut config = config();
    config.share_offset = 100_000;
    create_with(config);
}

#[test]
fun creation_accepts_an_offset_of_one_million() {
    let mut config = config();
    config.share_offset = 1_000_000;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EInvalidShareOffset, location = vault)]
fun creation_rejects_an_offset_below_one_thousand() {
    let mut config = config();
    config.share_offset = 999;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EInvalidShareOffset, location = vault)]
fun creation_rejects_an_offset_that_is_not_a_power_of_ten() {
    let mut config = config();
    config.share_offset = 2_000;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EInvalidShareOffset, location = vault)]
fun creation_rejects_an_offset_above_one_million() {
    let mut config = config();
    config.share_offset = 10_000_000;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EDecimalsMismatch, location = vault)]
fun creation_rejects_an_asset_with_different_decimals() {
    let (mut env, treasury, metadata) = setup(9);
    let _vault = env.create(treasury, metadata, config());
    abort
}

#[test, expected_failure(abort_code = vault::ENonzeroShareSupply, location = vault)]
fun creation_rejects_shares_minted_before_the_vault_exists() {
    let (mut env, mut treasury, metadata) = setup(DECIMALS);
    let _minted = treasury.mint(1, env.scenario.ctx());
    let _vault = env.create(treasury, metadata, config());
    abort
}

#[test]
fun creation_accepts_the_largest_bounds_and_durations() {
    let mut config = config();
    config.aum_increase_limit_bps = 10_000;
    config.aum_decrease_limit_bps = 10_000;
    config.cooldown_ms = 30 * MS_PER_DAY;
    config.fulfillment_window_ms = 90 * MS_PER_DAY;
    create_with(config);
}

#[test]
fun creation_accepts_a_window_that_never_expires() {
    let mut config = config();
    config.fulfillment_window_ms = 0;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EAumLimitAboveFull, location = vault)]
fun creation_rejects_an_aum_increase_bound_above_full() {
    let mut config = config();
    config.aum_increase_limit_bps = 10_001;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EAumLimitAboveFull, location = vault)]
fun creation_rejects_an_aum_decrease_bound_above_full() {
    let mut config = config();
    config.aum_decrease_limit_bps = 10_001;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::ECooldownTooLong, location = vault)]
fun creation_rejects_a_cooldown_above_thirty_days() {
    let mut config = config();
    config.cooldown_ms = 30 * MS_PER_DAY + 1;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EFulfillmentWindowTooLong, location = vault)]
fun creation_rejects_a_fulfillment_window_above_ninety_days() {
    let mut config = config();
    config.fulfillment_window_ms = 90 * MS_PER_DAY + 1;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EAllowListNotSupported, location = vault)]
fun coin_vault_rejects_an_enabled_allow_list() {
    let mut config = config();
    config.allow_list_enabled = true;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EAllowListNotSupported, location = vault)]
fun coin_vault_rejects_initial_allow_list_members() {
    let mut config = config();
    config.allowed_addresses = vector[ALICE];
    create_with(config);
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun creation_rejects_a_zero_owner() {
    let mut config = config();
    config.owner = @0x0;
    create_with(config);
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun creation_rejects_a_zero_operator() {
    let mut config = config();
    config.operators = vector[@0x0];
    create_with(config);
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun creation_rejects_a_retired_version_even_with_authorization_already_issued() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    env.retire_current_version();
    let _vault = env.create_authorized(&auth, treasury, metadata, config());
    abort
}
