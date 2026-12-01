#[test_only]
module upshift_vault::coin_entry_tests;

use std::{type_name, u64, unit_test::{assert_eq, destroy}};
use sui::{
    balance,
    clock::{Self, Clock},
    coin::{Self, Coin, DenyCapV2, TreasuryCap},
    coin_registry::{Self, Currency, MetadataCap},
    deny_list::{Self, DenyList},
    derived_object,
    event,
    test_scenario::{Self as ts, Scenario}
};
use upshift_vault::{
    aum_limits,
    auth::{Self, Auth},
    coin_entry,
    events::{
        Self,
        AumUpdated,
        ChangeCancelled,
        ChangeExecuted,
        ChangeScheduled,
        ConfigUpdated,
        Deposited,
        FeesCollected,
        HighWatermarkReset,
        ManagementFeeCharged,
        OperatorDeposited,
        OperatorWithdrew,
        OwnerAccepted,
        OwnerNominated,
        OwnerNominationCancelled,
        Paused,
        PerformanceFeeCharged,
        QueueAttached,
        QueueDetached,
        Redeemed,
        RoleGranted,
        RoleRevoked,
        SubaccountDeregistered,
        SubaccountRegistered,
        Unpaused,
        VaultCreated,
        WithdrawalCancelled,
        WithdrawalExpedited,
        WithdrawalFinalized,
        WithdrawalRequested,
    },
    fees::{Self, Collector},
    registry::{Self, Registry},
    roles::{Self, OperatorRole, OwnerRole, PauserRole, ProtocolAdminRole, VaultCreatorRole},
    share_math,
    timelock,
    vault::{Self, Vault},
    vault_params::{Self, VaultParams},
    versioning,
    withdrawal::{Self, WithdrawalRequest}
};

use fun vault::derive_address as Registry.derive_vault_address;
use fun withdrawal::derive_address as ID.derive_withdrawal_address;

/// Publisher of the core package; also holds VaultCreatorRole.
const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const OPERATOR: address = @0xC;
const ALICE: address = @0xD;
const BOB: address = @0xE;
/// Finalizer named on some withdrawal requests.
const CAROL: address = @0xF;
/// Address that receives finalized withdrawals.
const PAYOUT: address = @0x10;
/// Capital destinations the Owner registers.
const SUBACCOUNT: address = @0x11;
const OTHER_SUBACCOUNT: address = @0x12;
/// Fee recipients.
const COLLECTOR: address = @0x13;
const OTHER_COLLECTOR: address = @0x14;
/// Alerting system the Owner grants PauserRole.
const PAUSER: address = @0x15;

const DECIMALS: u8 = 6;
/// Par price for a 6-decimal share.
const PAR: u128 = 1_000_000;
const MS_PER_DAY: u64 = 86_400_000;
const MS_PER_HOUR: u64 = 3_600_000;
/// Half of the 365-day year that management fees are annualized over.
const HALF_YEAR_MS: u64 = 15_768_000_000;
const START_MS: u64 = 1_000;

public struct TEST_ASSET has key { id: UID }
public struct TEST_SHARE has key { id: UID }

/// Creation inputs with readable fields, so a test changes one before building VaultParams.
public struct Config has copy, drop {
    owner: address,
    operators: vector<address>,
    min_deposit: u64,
    deposit_cap: u64,
    max_deposit_amount: u64,
    max_withdrawal_amount: u64,
    aum_increase_limit_bps: u64,
    aum_decrease_limit_bps: u64,
    cooldown_ms: u64,
    fulfillment_window_ms: u64,
    timelock_delay_ms: u64,
    management_fee_bps: u64,
    performance_fee_rate: u64,
    instant_redemption_fee_bps: u64,
    watermark_window_ms: u64,
    fee_collectors: vector<Collector>,
    performance_fee_recipients: vector<Collector>,
}

/// Shared state of one test. The Registry stays taken for the whole scenario.
public struct Env {
    scenario: Scenario,
    registry: Registry,
    clock: Clock,
    asset_currency: Currency<TEST_ASSET>,
    share_currency: Currency<TEST_SHARE>,
    deny_list: DenyList,
    /// The asset is regulated, as USDC is, so a test can deny a subaccount.
    asset_deny_cap: DenyCapV2<TEST_ASSET>,
}

/// No minimum, no caps and no instant fee, so a test sets only the limit it exercises.
/// A 2% management fee and a 30-day watermark window. No performance fee and no recipients:
/// a test of the performance fee sets its rate and its recipients.
fun config(): Config {
    Config {
        owner: OWNER,
        operators: vector[OPERATOR],
        min_deposit: 0,
        deposit_cap: u64::max_value!(),
        max_deposit_amount: u64::max_value!(),
        max_withdrawal_amount: u64::max_value!(),
        aum_increase_limit_bps: 1_000,
        aum_decrease_limit_bps: 500,
        cooldown_ms: MS_PER_DAY,
        fulfillment_window_ms: 7 * MS_PER_DAY,
        timelock_delay_ms: 2 * MS_PER_DAY,
        management_fee_bps: 200,
        performance_fee_rate: 0,
        instant_redemption_fee_bps: 0,
        watermark_window_ms: 30 * MS_PER_DAY,
        fee_collectors: vector[],
        performance_fee_recipients: vector[],
    }
}

/// One third to COLLECTOR and two thirds to OTHER_COLLECTOR, so most splits leave dust.
fun two_collectors(): vector<Collector> {
    vector[fees::collector(COLLECTOR, 333_333), fees::collector(OTHER_COLLECTOR, 666_667)]
}

/// The default configuration with a 20% performance fee split between two recipients.
fun performance_config(): Config {
    let mut config = config();
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
    config
}

fun build(config: Config): VaultParams {
    vault_params::new(
        config.owner,
        config.operators,
        config.min_deposit,
        config.deposit_cap,
        config.max_deposit_amount,
        config.max_withdrawal_amount,
        config.aum_increase_limit_bps,
        config.aum_decrease_limit_bps,
        config.cooldown_ms,
        config.fulfillment_window_ms,
        config.timelock_delay_ms,
        fees::new_params(
            config.management_fee_bps,
            config.performance_fee_rate,
            config.instant_redemption_fee_bps,
            config.watermark_window_ms,
            config.fee_collectors,
            config.performance_fee_recipients,
        ),
    )
}

/// Register both currencies, publish the Registry and make ADMIN a vault creator.
/// Returns the zero-supply share capabilities that creation consumes.
fun setup(asset_decimals: u8): (Env, TreasuryCap<TEST_SHARE>, MetadataCap<TEST_SHARE>) {
    setup_currencies(asset_decimals, DECIMALS, false)
}

/// As setup, with the share's decimals chosen. A regulated share leaves its deny capability
/// outside the vault, as a share package other than the template could.
fun setup_currencies(
    asset_decimals: u8,
    share_decimals: u8,
    regulated_share: bool,
): (Env, TreasuryCap<TEST_SHARE>, MetadataCap<TEST_SHARE>) {
    let mut scenario = ts::begin(@0x0);
    let mut coin_registry = coin_registry::create_coin_data_registry_for_testing(scenario.ctx());
    let (mut asset_init, asset_treasury) = coin_registry.new_currency<TEST_ASSET>(
        asset_decimals,
        b"AST".to_string(),
        b"Test Asset".to_string(),
        b"".to_string(),
        b"".to_string(),
        scenario.ctx(),
    );
    let asset_deny_cap = asset_init.make_regulated(true, scenario.ctx());
    let (asset_currency, asset_metadata) = asset_init.finalize_unwrap_for_testing(scenario.ctx());
    let (mut share_init, treasury) = coin_registry.new_currency<TEST_SHARE>(
        share_decimals,
        b"SHR".to_string(),
        b"Test Share".to_string(),
        b"".to_string(),
        b"".to_string(),
        scenario.ctx(),
    );
    if (regulated_share) destroy(share_init.make_regulated(true, scenario.ctx()));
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
    let deny_list = deny_list::new_for_testing(scenario.ctx());
    // Start creation in its own transaction so that it sees only its own events.
    scenario.next_tx(ADMIN);
    (
        Env {
            scenario,
            registry,
            clock,
            asset_currency,
            share_currency,
            deny_list,
            asset_deny_cap,
        },
        treasury,
        metadata,
    )
}

/// An unshared vault built from `config`, with ALICE as the next sender.
fun setup_vault(config: Config): (Env, Vault<TEST_ASSET, TEST_SHARE>) {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let vault = env.create(treasury, metadata, config);
    env.scenario.next_tx(ALICE);
    (env, vault)
}

fun teardown(env: Env) {
    let Env {
        scenario,
        registry,
        clock,
        asset_currency,
        share_currency,
        deny_list,
        asset_deny_cap,
    } = env;
    ts::return_shared(registry);
    destroy(deny_list);
    destroy(asset_deny_cap);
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

/// Create with authorization the caller already holds, then have the nominated Owner accept in
/// a transaction of its own; ADMIN is the next sender. Creation's events are gone by then: a
/// test of them calls create_unaccepted.
fun create_authorized(
    env: &mut Env,
    auth: &Auth<Registry, VaultCreatorRole>,
    treasury: TreasuryCap<TEST_SHARE>,
    metadata: MetadataCap<TEST_SHARE>,
    config: Config,
): Vault<TEST_ASSET, TEST_SHARE> {
    let mut vault = env.create_unaccepted(auth, treasury, metadata, config);
    if (vault.roles().pending_owner().is_some()) {
        env.scenario.next_tx(config.owner);
        vault.accept_owner(&env.registry, &env.clock, env.scenario.ctx());
        env.scenario.next_tx(ADMIN);
    };
    vault
}

/// Create with ADMIN as the Owner and `config.owner` nominated.
fun create_unaccepted(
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

fun deposit(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    amount: u64,
): Coin<TEST_SHARE> {
    let payment = coin::mint_for_testing<TEST_ASSET>(amount, env.scenario.ctx());
    coin_entry::deposit(vault, &env.registry, payment, env.scenario.ctx())
}

fun deposit_checked(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    amount: u64,
    min_shares_out: u64,
): Coin<TEST_SHARE> {
    let payment = coin::mint_for_testing<TEST_ASSET>(amount, env.scenario.ctx());
    coin_entry::deposit_checked(vault, &env.registry, payment, min_shares_out, env.scenario.ctx())
}

fun redeem(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    shares: Coin<TEST_SHARE>,
): Coin<TEST_ASSET> {
    coin_entry::redeem(vault, &env.registry, shares, env.scenario.ctx())
}

fun redeem_checked(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    shares: Coin<TEST_SHARE>,
    min_assets_out: u64,
): Coin<TEST_ASSET> {
    coin_entry::redeem_checked(
        vault,
        &env.registry,
        shares,
        min_assets_out,
        env.scenario.ctx(),
    )
}

/// Issue Owner authorization, leaving OWNER as the sender.
fun owner_auth(env: &mut Env, vault: &Vault<TEST_ASSET, TEST_SHARE>): Auth<TEST_SHARE, OwnerRole> {
    env.scenario.next_tx(OWNER);
    vault.auth(&env.registry, env.scenario.ctx())
}

/// The Owner grants PAUSER the Pauser role; PAUSER is the next sender.
fun pauser_auth(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
): Auth<TEST_SHARE, PauserRole> {
    let auth = env.owner_auth(vault);
    vault.grant_pauser(&env.registry, &auth, PAUSER);
    env.scenario.next_tx(PAUSER);
    vault.auth(&env.registry, env.scenario.ctx())
}

/// The Owner pauses the vault; ALICE is the next sender.
fun owner_pauses(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>) {
    let auth = env.owner_auth(vault);
    vault.pause(&env.registry, &auth);
    env.scenario.next_tx(ALICE);
}

/// The Owner attaches the withdrawal queue; ALICE is the next sender.
fun owner_attaches_queue(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>) {
    let auth = env.owner_auth(vault);
    vault.attach_withdrawal_queue(&env.registry, &auth);
    env.scenario.next_tx(ALICE);
}

/// The Owner detaches the withdrawal queue; ALICE is the next sender.
fun owner_detaches_queue(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>) {
    let auth = env.owner_auth(vault);
    vault.detach_withdrawal_queue(&env.registry, &auth);
    env.scenario.next_tx(ALICE);
}

/// A vault with the queue attached and 1,000,000 shares held by ALICE, the next sender.
fun setup_queue(config: Config): (Env, Vault<TEST_ASSET, TEST_SHARE>, Coin<TEST_SHARE>) {
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000);
    env.owner_attaches_queue(&mut vault);
    (env, vault, shares)
}

/// Request a withdrawal paid to PAYOUT that anyone may finalize.
fun request(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    shares: Coin<TEST_SHARE>,
    request_id: u64,
): WithdrawalRequest<TEST_SHARE> {
    env.request_to(vault, shares, request_id, PAYOUT, option::none())
}

fun request_to(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    shares: Coin<TEST_SHARE>,
    request_id: u64,
    payout: address,
    finalizer: Option<address>,
): WithdrawalRequest<TEST_SHARE> {
    coin_entry::request_withdrawal(
        vault,
        &env.registry,
        shares,
        request_id,
        payout,
        finalizer,
        &env.clock,
        env.scenario.ctx(),
    )
}

fun cancel(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    request: WithdrawalRequest<TEST_SHARE>,
): Coin<TEST_SHARE> {
    coin_entry::cancel_withdrawal(vault, &env.registry, request, env.scenario.ctx())
}

/// Set the test clock to `elapsed_ms` after the start.
fun advance_to(env: &mut Env, elapsed_ms: u64) {
    env.clock.set_for_testing(START_MS + elapsed_ms);
}

fun finalize(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    request: WithdrawalRequest<TEST_SHARE>,
) {
    vault.finalize_withdrawal(&env.registry, request, &env.clock, env.scenario.ctx());
}

fun finalize_checked(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    request: WithdrawalRequest<TEST_SHARE>,
    min_assets_out: u64,
) {
    vault.finalize_withdrawal_checked(
        &env.registry,
        request,
        min_assets_out,
        &env.clock,
        env.scenario.ctx(),
    );
}

/// A request of TEST_SHARE that was not made through `vault`: it is derived from another UID.
fun stray_request(env: &mut Env): WithdrawalRequest<TEST_SHARE> {
    let mut other = object::new(env.scenario.ctx());
    let request = withdrawal::new(
        &mut other,
        balance::create_for_testing<TEST_SHARE>(1_000),
        ALICE,
        1,
        PAYOUT,
        option::none(),
        0,
        0,
        u64::max_value!(),
        &env.clock,
    );
    destroy(other);
    request
}

/// Issue Operator authorization, leaving OPERATOR as the sender.
fun operator_auth(
    env: &mut Env,
    vault: &Vault<TEST_ASSET, TEST_SHARE>,
): Auth<TEST_SHARE, OperatorRole> {
    env.scenario.next_tx(OPERATOR);
    vault.auth(&env.registry, env.scenario.ctx())
}

/// The Owner registers `subaccount`; ALICE is the next sender.
fun owner_registers(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>, subaccount: address) {
    let auth = env.owner_auth(vault);
    vault.register_subaccount(&env.registry, &auth, subaccount);
    env.scenario.next_tx(ALICE);
}

/// The Operator sends idle capital to `subaccount`; ALICE is the next sender.
fun operator_deploys(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    subaccount: address,
    amount: u64,
) {
    let auth = env.operator_auth(vault);
    vault.operator_withdraw(&env.registry, &env.deny_list, &auth, subaccount, amount);
    env.scenario.next_tx(ALICE);
}

/// The Operator returns capital; ALICE is the next sender.
fun operator_returns(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>, amount: u64) {
    let auth = env.operator_auth(vault);
    let payment = coin::mint_for_testing<TEST_ASSET>(amount, env.scenario.ctx());
    vault.operator_deposit(&env.registry, payment, &auth);
    env.scenario.next_tx(ALICE);
}

/// A vault holding ALICE's deposit of 1,000,000 with `deployed` of it sent to SUBACCOUNT.
/// ALICE is the next sender.
fun setup_deployed(deployed: u64): (Env, Vault<TEST_ASSET, TEST_SHARE>) {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, deployed);
    (env, vault)
}

/// The Operator reports deployed AUM at the current test time; ALICE is the next sender.
fun operator_reports(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>, deployed_aum: u64) {
    let auth = env.operator_auth(vault);
    vault.operator_update_aum(&env.registry, &auth, deployed_aum, &env.clock);
    env.scenario.next_tx(ALICE);
}

/// Bring the ledger to `idle` and `deployed_aum` through real operations, the way
/// deployments, AUM reports and returns would. ALICE is the next sender.
/// Leaves SUBACCOUNT registered and every AUM bound at 100%.
fun set_ledger(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    idle: u64,
    deployed_aum: u64,
) {
    let owner = env.owner_auth(vault);
    vault.register_subaccount(&env.registry, &owner, SUBACCOUNT);
    vault.set_aum_limits(&env.registry, &owner, 10_000, 10_000);

    let operator = env.operator_auth(vault);
    // Deploy everything first, so that one reported value carries the whole ledger.
    let held = vault.idle_assets();
    if (held > 0)
        vault.operator_withdraw(&env.registry, &env.deny_list, &operator, SUBACCOUNT, held);
    let target = idle + deployed_aum;
    while (vault.deployed_aum() != target) {
        // A report can at most double the value; each one gets a new cumulative window.
        vault.set_aum_cumulative_limits(&env.registry, &owner, 10_000, 10_000);
        let reported = if (vault.deployed_aum() == 0) target
        else target.min(vault.deployed_aum() * 2);
        vault.operator_update_aum(&env.registry, &operator, reported, &env.clock);
    };
    if (idle > 0) {
        let payment = coin::mint_for_testing<TEST_ASSET>(idle, env.scenario.ctx());
        vault.operator_deposit(&env.registry, payment, &operator);
    };
    env.scenario.next_tx(ALICE);
}

// === Denied subaccounts ===

/// Certora I-04: a subaccount denied for the asset could not send the capital back. A deny takes
/// effect for sending at once, so the check sees it in the epoch it was made.
#[test, expected_failure(abort_code = vault::ESubaccountDenied, location = vault)]
fun capital_is_not_sent_to_a_subaccount_on_the_asset_deny_list() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    coin::deny_list_v2_add(
        &mut env.deny_list,
        &mut env.asset_deny_cap,
        SUBACCOUNT,
        env.scenario.ctx(),
    );
    env.operator_deploys(&mut vault, SUBACCOUNT, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EAssetPaused, location = vault)]
fun capital_is_not_sent_while_the_asset_issuer_pauses_the_asset() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    coin::deny_list_v2_enable_global_pause(
        &mut env.deny_list,
        &mut env.asset_deny_cap,
        env.scenario.ctx(),
    );
    env.operator_deploys(&mut vault, SUBACCOUNT, 1);
    abort
}

#[test]
fun capital_still_goes_to_a_subaccount_that_is_not_denied() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.owner_registers(&mut vault, OTHER_SUBACCOUNT);
    coin::deny_list_v2_add(
        &mut env.deny_list,
        &mut env.asset_deny_cap,
        OTHER_SUBACCOUNT,
        env.scenario.ctx(),
    );
    env.operator_deploys(&mut vault, SUBACCOUNT, 1);
    assert_eq!(vault.deployed_aum(), 1);
    destroy(vault);
    env.teardown();
}

// === Creation ===

#[test]
fun creation_shares_a_derived_vault_that_holds_both_capabilities() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let (treasury_id, metadata_id) = (object::id(&treasury), object::id(&metadata));
    let vault_id = env.create_and_share(treasury, metadata, config());
    assert_eq!(vault_id.to_address(), env.registry.derive_vault_address<TEST_SHARE>());
    // The creator is the Owner until the nominee accepts.
    assert_eq!(
        event::events_by_type<VaultCreated<TEST_ASSET, TEST_SHARE>>(),
        vector[events::vault_created_for_testing(vault_id, ADMIN)],
    );
    assert_eq!(
        event::events_by_type<OwnerNominated<TEST_ASSET, TEST_SHARE>>(),
        vector[events::owner_nominated_for_testing(vault_id, OWNER, START_MS + MS_PER_DAY)],
    );
    assert_eq!(
        event::events_by_type<RoleGranted>(),
        vector[
            events::role_granted_for_testing(
                vault_id,
                type_name::with_original_ids<OperatorRole>(),
                OPERATOR,
            ),
        ],
    );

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
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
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
    assert_eq!(vault.decimals(), DECIMALS);

    assert_eq!(vault.idle_assets(), 0);
    assert_eq!(vault.deployed_aum(), 0);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.total_assets(&env.registry), 0);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.share_price(&env.registry), PAR);

    assert_eq!(vault.min_deposit(), 11);
    assert_eq!(vault.deposit_cap(), 12);
    assert_eq!(vault.max_deposit_amount(), 13);
    assert_eq!(vault.max_withdrawal_amount(), 14);
    assert_eq!(vault.aum_limits().increase_bps(), 15);
    assert_eq!(vault.aum_limits().decrease_bps(), 16);
    assert_eq!(vault.aum_limits().cumulative_increase_bps(), 1_000);
    assert_eq!(vault.aum_limits().cumulative_decrease_bps(), 500);
    assert_eq!(vault.aum_limits().window_base(), 0);
    assert_eq!(vault.cooldown_ms(), 17);
    assert_eq!(vault.fulfillment_window_ms(), 18);
    assert_eq!(vault.timelock_delay_ms(), 19);

    assert!(!vault.paused());
    assert!(!vault.queue_attached());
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
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let vault = env.create_unaccepted(&auth, treasury, metadata, config);
    assert_eq!(event::events_by_type<RoleGranted>().length(), 2);
    assert!(vault.roles().has_role<OperatorRole>(OPERATOR));
    assert!(vault.roles().has_role<OperatorRole>(ALICE));
    assert!(!vault.roles().has_role<OperatorRole>(OWNER));
    destroy(vault);
    env.teardown();
}

/// Certora L-03: the Owner in the creation inputs must accept before it holds the vault. Until
/// then the creator is the Owner, so the vault can be paused and configured.
#[test]
fun the_creator_owns_the_vault_until_the_nominated_owner_accepts() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let mut vault = env.create_unaccepted(&auth, treasury, metadata, config());
    assert_eq!(vault.roles().owner(), option::some(ADMIN));
    let nomination = vault.roles().pending_owner().destroy_some();
    assert_eq!(nomination.nominee(), OWNER);
    assert_eq!(nomination.expires_at_ms(), START_MS + MS_PER_DAY);

    env.scenario.next_tx(ADMIN);
    let creator = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.pause(&env.registry, &creator);
    assert!(vault.paused());

    env.scenario.next_tx(OWNER);
    vault.accept_owner(&env.registry, &env.clock, env.scenario.ctx());
    assert_eq!(vault.roles().owner(), option::some(OWNER));
    assert_eq!(vault.roles().pending_owner(), option::none());
    destroy(vault);
    env.teardown();
}

/// A mistyped Owner never accepts; the creator keeps the vault and nominates again.
#[test]
fun the_creator_can_replace_a_nominated_owner_that_never_accepts() {
    let mut config = config();
    config.owner = @0xDEAD;
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let mut vault = env.create_unaccepted(&auth, treasury, metadata, config);
    env.advance_to(2 * MS_PER_DAY);
    env.scenario.next_tx(ADMIN);
    let creator = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.nominate_owner(&env.registry, &creator, OWNER, &env.clock);
    env.scenario.next_tx(OWNER);
    vault.accept_owner(&env.registry, &env.clock, env.scenario.ctx());
    assert_eq!(vault.roles().owner(), option::some(OWNER));
    destroy(vault);
    env.teardown();
}

#[test]
fun a_creator_that_is_the_owner_holds_the_vault_at_once() {
    let mut config = config();
    config.owner = ADMIN;
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let vault = env.create_unaccepted(&auth, treasury, metadata, config);
    assert_eq!(vault.roles().owner(), option::some(ADMIN));
    assert_eq!(vault.roles().pending_owner(), option::none());
    assert_eq!(event::events_by_type<OwnerNominated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun a_nominated_owner_has_no_authority_before_accepting() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let vault = env.create_unaccepted(&auth, treasury, metadata, config());
    env.scenario.next_tx(OWNER);
    let _owner = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = vault::EDecimalsMismatch, location = vault)]
fun creation_rejects_an_asset_with_different_decimals() {
    let (mut env, treasury, metadata) = setup(9);
    let _vault = env.create(treasury, metadata, config());
    abort
}

#[test]
fun creation_accepts_18_decimals() {
    let (mut env, treasury, metadata) = setup_currencies(18, 18, false);
    let vault = env.create(treasury, metadata, config());
    assert_eq!(vault.decimals(), 18);
    assert_eq!(vault.share_price(&env.registry), 1_000_000_000_000_000_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EDecimalsTooLarge, location = vault)]
fun creation_rejects_more_than_18_decimals() {
    let (mut env, treasury, metadata) = setup_currencies(19, 19, false);
    let _vault = env.create(treasury, metadata, config());
    abort
}

#[test, expected_failure(abort_code = vault::ERegulatedShare, location = vault)]
fun creation_rejects_a_regulated_share_currency() {
    let (mut env, treasury, metadata) = setup_currencies(DECIMALS, DECIMALS, true);
    assert!(env.share_currency.is_regulated());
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

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun creation_rejects_an_aum_increase_bound_above_full() {
    let mut config = config();
    config.aum_increase_limit_bps = 10_001;
    create_with(config);
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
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

#[test, expected_failure(abort_code = vault::EZeroTransactionLimit, location = vault)]
fun creation_rejects_a_zero_deposit_maximum() {
    let mut config = config();
    config.max_deposit_amount = 0;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EZeroTransactionLimit, location = vault)]
fun creation_rejects_a_zero_withdrawal_maximum() {
    let mut config = config();
    config.max_withdrawal_amount = 0;
    create_with(config);
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun creation_rejects_a_zero_owner() {
    let mut config = config();
    config.owner = @0x0;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EInvalidOwner, location = vault)]
fun creation_rejects_the_vault_address_as_owner() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let mut config = config();
    config.owner = env.registry.derive_vault_address<TEST_SHARE>();
    let _vault = env.create(treasury, metadata, config);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidOwner, location = vault)]
fun creation_rejects_the_registry_address_as_owner() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let mut config = config();
    config.owner = object::id_address(&env.registry);
    let _vault = env.create(treasury, metadata, config);
    abort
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

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun sharing_through_a_retired_version_is_rejected() {
    let (mut env, vault) = setup_vault(config());
    env.retire_current_version();
    coin_entry::share_vault(vault, &env.registry);
    abort
}

// === Deposit ===

#[test]
fun vault_accepts_a_deposit_before_it_is_shared() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    // Created and shared in one transaction, as only a new object can be shared.
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let mut vault = env.create_unaccepted(&auth, treasury, metadata, config());
    let shares = env.deposit(&mut vault, 1_000_000);
    let vault_id = object::id(&vault);
    coin_entry::share_vault(vault, &env.registry);

    env.scenario.next_tx(ALICE);
    let vault = env.scenario.take_shared_by_id<Vault<TEST_ASSET, TEST_SHARE>>(vault_id);
    assert_eq!(shares.value(), 1_000_000);
    assert_eq!(vault.total_supply(), 1_000_000);
    ts::return_shared(vault);
    destroy(shares);
    env.teardown();
}

#[test]
fun first_deposit_mints_one_share_per_asset_unit() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    assert_eq!(shares.value(), 1_000_000);
    assert_eq!(vault.idle_assets(), 1_000_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    assert_eq!(vault.total_supply(), 1_000_000);
    assert_eq!(vault.share_price(&env.registry), PAR);
    assert_eq!(
        event::events_by_type<Deposited<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::deposited_for_testing(
                object::id(&vault),
                ALICE,
                ALICE,
                1_000_000,
                1_000_000,
                1_000_000,
                1_000_000,
            ),
        ],
    );
    // The watermark of a new vault is already at par, so nothing is reset.
    assert_eq!(event::events_by_type<HighWatermarkReset<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun first_deposit_of_one_unit_mints_one_share() {
    let (mut env, mut vault) = setup_vault(config());
    // With no minimum deposit set, nothing else puts a floor under the first deposit.
    let shares = env.deposit(&mut vault, 1);
    assert_eq!(shares.value(), 1);
    assert_eq!(vault.total_supply(), 1);
    assert_eq!(vault.total_assets(&env.registry), 1);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_above_par_matches_its_preview_and_reports_the_ledger_after_it() {
    let (mut env, mut vault) = setup_vault(config());
    let alice_shares = env.deposit(&mut vault, 1_000_000);
    // A reported gain of 500,000: one share is now worth 1.5 asset units.
    env.set_ledger(&mut vault, 1_000_000, 500_000);

    env.scenario.next_tx(BOB);
    assert_eq!(vault.preview_deposit(&env.registry, 300_000), 200_000);
    let bob_shares = env.deposit(&mut vault, 300_000);
    assert_eq!(bob_shares.value(), 200_000);
    assert_eq!(
        event::events_by_type<Deposited<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::deposited_for_testing(
                object::id(&vault),
                BOB,
                BOB,
                300_000,
                200_000,
                1_800_000,
                1_200_000,
            ),
        ],
    );
    destroy(alice_shares);
    destroy(bob_shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_into_assets_left_with_no_supply_mints_at_par() {
    // No shares are outstanding, and the 10,000 left idle is owed as fees.
    let (mut env, mut vault) = setup_unpaid_fees(0);
    // The Operator deploys it and reports a gain of 500, which belongs to no holder.
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 10_000);
    env.operator_reports(&mut vault, 10_500);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.total_assets(&env.registry), 500);
    assert_eq!(vault.share_price(&env.registry), PAR);
    assert_eq!(vault.preview_deposit(&env.registry, 150_000), 150_000);
    let shares = env.deposit(&mut vault, 150_000);
    assert_eq!(shares.value(), 150_000);
    // The depositor holds every share, so what was there is now theirs.
    assert_eq!(vault.total_assets(&env.registry), 150_500);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_and_redemption_round_down_at_an_uneven_price_above_par() {
    let (mut env, mut vault) = setup_vault(config());
    let alice_shares = env.deposit(&mut vault, 1_000_000);
    // 1,500,001 on 1,000,000 shares: the price does not divide evenly.
    env.set_ledger(&mut vault, 1_500_001, 0);

    env.scenario.next_tx(BOB);
    // 300,000 * 1,000,000 / 1,500,001 is 199,999.87.
    let bob_shares = env.deposit(&mut vault, 300_000);
    assert_eq!(bob_shares.value(), 199_999);
    // 199,999 * 1,800,001 / 1,199,999 is 299,998.92.
    let bob_assets = env.redeem(&mut vault, bob_shares);
    assert_eq!(bob_assets.value(), 299_998);
    // Both roundings stay with the remaining holder.
    assert_eq!(vault.total_assets(&env.registry), 1_500_003);
    assert_eq!(vault.total_supply(), 1_000_000);
    destroy(alice_shares);
    destroy(bob_assets);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_at_the_minimum_succeeds() {
    let mut config = config();
    config.min_deposit = 150_000;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 150_000);
    assert_eq!(shares.value(), 150_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EBelowMinDeposit, location = vault)]
fun deposit_below_the_minimum_is_rejected() {
    let mut config = config();
    config.min_deposit = 150_000;
    let (mut env, mut vault) = setup_vault(config);
    let _shares = env.deposit(&mut vault, 149_999);
    abort
}

#[test]
fun deposit_at_the_per_transaction_maximum_succeeds() {
    let mut config = config();
    config.max_deposit_amount = 500_000;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 500_000);
    assert_eq!(shares.value(), 500_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EAboveMaxDeposit, location = vault)]
fun deposit_above_the_per_transaction_maximum_is_rejected() {
    let mut config = config();
    config.max_deposit_amount = 500_000;
    let (mut env, mut vault) = setup_vault(config);
    let _shares = env.deposit(&mut vault, 500_001);
    abort
}

#[test]
fun deposit_that_fills_the_vault_cap_exactly_succeeds() {
    let mut config = config();
    config.deposit_cap = 1_000_000;
    let (mut env, mut vault) = setup_vault(config);
    let first = env.deposit(&mut vault, 600_000);
    let second = env.deposit(&mut vault, 400_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    destroy(first);
    destroy(second);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EDepositCapExceeded, location = vault)]
fun deposit_one_unit_over_the_vault_cap_is_rejected() {
    let mut config = config();
    config.deposit_cap = 1_000_000;
    let (mut env, mut vault) = setup_vault(config);
    let _first = env.deposit(&mut vault, 600_000);
    let _second = env.deposit(&mut vault, 400_001);
    abort
}

#[test, expected_failure(abort_code = vault::EDepositCapExceeded, location = vault)]
fun vault_cap_counts_reported_gains_as_well_as_deposits() {
    let mut config = config();
    config.deposit_cap = 1_000_000;
    let (mut env, mut vault) = setup_vault(config);
    let _first = env.deposit(&mut vault, 600_000);
    // Deposits total 600,000, but total assets are 900,000 after a reported gain.
    env.set_ledger(&mut vault, 600_000, 300_000);
    let _second = env.deposit(&mut vault, 100_001);
    abort
}

#[test]
fun deposit_that_fills_the_vault_cap_after_reported_gains_succeeds() {
    let mut config = config();
    config.deposit_cap = 1_000_000;
    let (mut env, mut vault) = setup_vault(config);
    let first = env.deposit(&mut vault, 600_000);
    // The reported gain is counted once: 900,000 of the 1,000,000 cap is used.
    env.set_ledger(&mut vault, 600_000, 300_000);
    let second = env.deposit(&mut vault, 100_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    destroy(first);
    destroy(second);
    destroy(vault);
    env.teardown();
}

#[test]
fun checked_deposit_at_its_minimum_output_succeeds() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit_checked(&mut vault, 1_000_000, 1_000_000);
    assert_eq!(shares.value(), 1_000_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ESlippageExceeded, location = vault)]
fun checked_deposit_below_its_minimum_output_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _shares = env.deposit_checked(&mut vault, 1_000_000, 1_000_001);
    abort
}

#[test, expected_failure(abort_code = vault::EZeroShares, location = vault)]
fun deposit_too_small_to_mint_a_share_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _first = env.deposit(&mut vault, 1_000_000);
    // One share is now worth four asset units.
    env.set_ledger(&mut vault, 1_000_000, 3_000_000);
    let _shares = env.deposit(&mut vault, 1);
    abort
}

#[test, expected_failure(abort_code = vault::ESlippageExceeded, location = vault)]
fun checked_deposit_that_mints_nothing_reports_slippage_first() {
    let (mut env, mut vault) = setup_vault(config());
    let _first = env.deposit(&mut vault, 1_000_000);
    env.set_ledger(&mut vault, 1_000_000, 3_000_000);
    let _shares = env.deposit_checked(&mut vault, 1, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EZeroShares, location = vault)]
fun deposit_of_an_empty_coin_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _first = env.deposit(&mut vault, 1_000_000);
    let _shares = env.deposit(&mut vault, 0);
    abort
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun deposit_into_a_vault_that_lost_everything_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _first = env.deposit(&mut vault, 1_000_000);
    // Shares are outstanding but no assets back them, so no price can admit a newcomer.
    env.set_ledger(&mut vault, 0, 0);
    let _shares = env.deposit(&mut vault, 1_000_000);
    abort
}

#[test, expected_failure(abort_code = share_math::EOutputOverflow, location = share_math)]
fun deposit_whose_share_count_overflows_after_a_deep_loss_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _first = env.deposit(&mut vault, 1_000_000);
    // One asset unit backs a million shares, so each deposited unit mints a million more.
    env.set_ledger(&mut vault, 1, 0);
    let _shares = env.deposit(&mut vault, 100_000_000_000_000);
    abort
}

#[test]
fun assets_sent_to_the_vault_address_stay_outside_the_ledger() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    let donation = coin::mint_for_testing<TEST_ASSET>(5_000_000, env.scenario.ctx());
    transfer::public_transfer(donation, object::id_address(&vault));
    env.scenario.next_tx(ALICE);
    assert_eq!(vault.idle_assets(), 1_000_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    assert_eq!(vault.share_price(&env.registry), PAR);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPaused, location = vault)]
fun deposit_while_paused_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    let _shares = env.deposit(&mut vault, 1_000_000);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun deposit_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.retire_current_version();
    let _shares = env.deposit(&mut vault, 1_000_000);
    abort
}

// Reads that apply the pricing rules stop with the version, so that code linked to a retired
// package gets no value instead of one computed by old rules.

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun total_assets_through_a_retired_version_is_rejected() {
    let (mut env, vault) = setup_vault(config());
    env.retire_current_version();
    vault.total_assets(&env.registry);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun share_price_through_a_retired_version_is_rejected() {
    let (mut env, vault) = setup_vault(config());
    env.retire_current_version();
    vault.share_price(&env.registry);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun deposit_preview_through_a_retired_version_is_rejected() {
    let (mut env, vault) = setup_vault(config());
    env.retire_current_version();
    vault.preview_deposit(&env.registry, 1_000_000);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun redemption_preview_through_a_retired_version_is_rejected() {
    let (mut env, vault) = setup_vault(config());
    env.retire_current_version();
    vault.preview_redemption(&env.registry, 1_000_000, true);
    abort
}

#[test]
fun plain_reads_still_answer_through_a_retired_version() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.retire_current_version();
    assert_eq!(vault.idle_assets(), 1_000_000);
    assert_eq!(vault.total_supply(), 1_000_000);
    assert_eq!(vault.deployed_aum(), 0);
    destroy(vault);
    env.teardown();
}

// The Coin entry points pass the sender as both payer and receiver, so two different
// addresses are exercised by calling the vault directly.

#[test]
fun deposit_for_another_receiver_reports_payer_and_receiver() {
    let (env, mut vault) = setup_vault(config());
    let payment = balance::create_for_testing<TEST_ASSET>(1_000_000);
    let shares = vault.deposit(&env.registry, payment, ALICE, BOB, 0);
    assert_eq!(shares.value(), 1_000_000);
    assert_eq!(
        event::events_by_type<Deposited<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::deposited_for_testing(
                object::id(&vault),
                ALICE,
                BOB,
                1_000_000,
                1_000_000,
                1_000_000,
                1_000_000,
            ),
        ],
    );
    destroy(shares);
    destroy(vault);
    env.teardown();
}

// === Redeem ===

#[test]
fun redeeming_right_after_depositing_returns_the_deposit_when_no_fee_is_set() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    let assets = env.redeem(&mut vault, shares);
    assert_eq!(assets.value(), 1_000_000);
    assert_eq!(vault.idle_assets(), 0);
    assert_eq!(vault.total_assets(&env.registry), 0);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(
        event::events_by_type<Redeemed<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::redeemed_for_testing(
                object::id(&vault),
                ALICE,
                ALICE,
                1_000_000,
                1_000_000,
                1_000_000,
                0,
                0,
                0,
            ),
        ],
    );
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test]
fun instant_fee_rounds_up_into_the_collectable_pool_and_matches_the_preview() {
    let mut config = config();
    config.instant_redemption_fee_bps = 50;
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    // 0.5% of 333,333 is 1,666.665, which rounds up to 1,667.
    let (gross, net) = vault.preview_redemption(&env.registry, 333_333, true);
    assert_eq!(gross, 333_333);
    assert_eq!(net, 331_666);
    let (queued_gross, queued_net) = vault.preview_redemption(&env.registry, 333_333, false);
    assert_eq!(queued_gross, 333_333);
    assert_eq!(queued_net, 333_333);

    env.scenario.next_tx(ALICE);
    let part = shares.split(333_333, env.scenario.ctx());
    let assets = env.redeem(&mut vault, part);
    assert_eq!(assets.value(), 331_666);
    assert_eq!(vault.total_collectable_fees(), 1_667);
    // The fee stays in idle; total assets fall by the gross amount.
    assert_eq!(vault.idle_assets(), 668_334);
    assert_eq!(vault.total_assets(&env.registry), 666_667);
    assert_eq!(vault.total_supply(), 666_667);
    assert_eq!(
        event::events_by_type<Redeemed<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::redeemed_for_testing(
                object::id(&vault),
                ALICE,
                ALICE,
                333_333,
                333_333,
                331_666,
                1_667,
                666_667,
                666_667,
            ),
        ],
    );
    destroy(shares);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test]
fun redemption_at_the_gross_cap_succeeds() {
    let mut config = config();
    config.max_withdrawal_amount = 500_000;
    config.instant_redemption_fee_bps = 50;
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    let part = shares.split(500_000, env.scenario.ctx());
    let assets = env.redeem(&mut vault, part);
    assert_eq!(assets.value(), 497_500);
    destroy(shares);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EAboveMaxWithdrawal, location = vault)]
fun redemption_over_the_gross_cap_is_rejected_even_when_net_is_under_it() {
    let mut config = config();
    config.max_withdrawal_amount = 500_000;
    config.instant_redemption_fee_bps = 50;
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    // Gross is 500,001; after the 2,501 fee the net of 497,500 is under the cap.
    let part = shares.split(500_001, env.scenario.ctx());
    let _assets = env.redeem(&mut vault, part);
    abort
}

#[test]
fun checked_redemption_at_its_minimum_output_succeeds() {
    let (mut env, mut vault) = setup_vault(config());
    let mut shares = env.deposit(&mut vault, 1_000_000);
    let part = shares.split(400_000, env.scenario.ctx());
    let assets = env.redeem_checked(&mut vault, part, 400_000);
    assert_eq!(assets.value(), 400_000);
    destroy(shares);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ESlippageExceeded, location = vault)]
fun checked_redemption_below_its_minimum_output_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let mut shares = env.deposit(&mut vault, 1_000_000);
    let part = shares.split(400_000, env.scenario.ctx());
    let _assets = env.redeem_checked(&mut vault, part, 400_001);
    abort
}

#[test]
fun checked_redemption_at_its_minimum_after_the_fee_succeeds() {
    let mut config = config();
    config.instant_redemption_fee_bps = 50;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000);
    // Gross 1,000,000 less a fee of 5,000.
    let assets = env.redeem_checked(&mut vault, shares, 995_000);
    assert_eq!(assets.value(), 995_000);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ESlippageExceeded, location = vault)]
fun checked_redemption_compares_its_minimum_with_the_amount_after_the_fee() {
    let mut config = config();
    config.instant_redemption_fee_bps = 50;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000);
    // The gross amount of 1,000,000 meets the minimum; the 995,000 paid does not.
    let _assets = env.redeem_checked(&mut vault, shares, 995_001);
    abort
}

#[test]
fun redemption_that_takes_all_idle_capital_succeeds() {
    let (mut env, mut vault) = setup_vault(config());
    let mut shares = env.deposit(&mut vault, 1_000_000);
    // 600,000 of the deposit is deployed; the price is still par.
    env.set_ledger(&mut vault, 400_000, 600_000);
    let part = shares.split(400_000, env.scenario.ctx());
    let assets = env.redeem(&mut vault, part);
    assert_eq!(assets.value(), 400_000);
    assert_eq!(vault.idle_assets(), 0);
    destroy(shares);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EInsufficientLiquidity, location = vault)]
fun redemption_one_unit_beyond_idle_capital_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let mut shares = env.deposit(&mut vault, 1_000_000);
    env.set_ledger(&mut vault, 400_000, 600_000);
    let part = shares.split(400_001, env.scenario.ctx());
    let _assets = env.redeem(&mut vault, part);
    abort
}

#[test]
fun idle_capital_needs_to_cover_the_net_payout_not_the_gross_amount() {
    let mut config = config();
    config.instant_redemption_fee_bps = 50;
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    // Gross is 400,000 and the fee 2,000: idle covers the 398,000 payout exactly.
    env.set_ledger(&mut vault, 398_000, 602_000);
    let part = shares.split(400_000, env.scenario.ctx());
    let assets = env.redeem(&mut vault, part);
    assert_eq!(assets.value(), 398_000);
    assert_eq!(vault.idle_assets(), 0);
    assert_eq!(vault.total_collectable_fees(), 2_000);
    assert_eq!(vault.total_assets(&env.registry), 600_000);
    destroy(shares);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EQueueAttached, location = vault)]
fun instant_redemption_is_rejected_while_a_queue_is_attached() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    env.owner_attaches_queue(&mut vault);
    let _assets = env.redeem(&mut vault, shares);
    abort
}

#[test, expected_failure(abort_code = vault::EPaused, location = vault)]
fun redemption_while_paused_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    env.owner_pauses(&mut vault);
    let _assets = env.redeem(&mut vault, shares);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun redemption_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    env.retire_current_version();
    let _assets = env.redeem(&mut vault, shares);
    abort
}

#[test]
fun redemption_to_another_recipient_reports_holder_and_recipient() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    let assets = vault.redeem(&env.registry, shares.into_balance(), ALICE, BOB, 0);
    assert_eq!(assets.value(), 1_000_000);
    assert_eq!(
        event::events_by_type<Redeemed<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::redeemed_for_testing(
                object::id(&vault),
                ALICE,
                BOB,
                1_000_000,
                1_000_000,
                1_000_000,
                0,
                0,
                0,
            ),
        ],
    );
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EZeroAssets, location = vault)]
fun redemption_too_small_to_pay_an_asset_unit_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let mut shares = env.deposit(&mut vault, 1_000_000);
    // After a deep loss ten shares are worth one asset unit.
    env.set_ledger(&mut vault, 100_000, 0);
    let part = shares.split(1, env.scenario.ctx());
    let _assets = env.redeem(&mut vault, part);
    abort
}

#[test, expected_failure(abort_code = vault::ESlippageExceeded, location = vault)]
fun checked_redemption_that_pays_nothing_reports_slippage_first() {
    let (mut env, mut vault) = setup_vault(config());
    let mut shares = env.deposit(&mut vault, 1_000_000);
    env.set_ledger(&mut vault, 100_000, 0);
    let part = shares.split(1, env.scenario.ctx());
    let _assets = env.redeem_checked(&mut vault, part, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EZeroAssets, location = vault)]
fun redemption_of_an_empty_coin_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _shares = env.deposit(&mut vault, 1_000_000);
    let empty = coin::zero<TEST_SHARE>(env.scenario.ctx());
    let _assets = env.redeem(&mut vault, empty);
    abort
}

#[test, expected_failure(abort_code = vault::EZeroAssets, location = vault)]
fun redemption_is_rejected_when_the_fee_would_take_everything() {
    let mut config = config();
    config.instant_redemption_fee_bps = 10_000;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000);
    let _assets = env.redeem(&mut vault, shares);
    abort
}

#[test, expected_failure(abort_code = share_math::ESharePriceUndefined, location = share_math)]
fun redemption_from_a_vault_that_lost_everything_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    env.set_ledger(&mut vault, 0, 0);
    let _assets = env.redeem(&mut vault, shares);
    abort
}

#[test]
fun last_holder_leaving_above_par_takes_every_asset() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    // A gain of 500,000 was returned to idle.
    env.set_ledger(&mut vault, 1_500_000, 0);
    let assets = env.redeem(&mut vault, shares);
    assert_eq!(assets.value(), 1_500_000);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.total_assets(&env.registry), 0);
    // The vault is empty again, so the next deposit is at par.
    assert_eq!(vault.preview_deposit(&env.registry, 150_000), 150_000);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test]
fun redeeming_the_whole_supply_after_a_loss_pays_exactly_total_assets() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    env.set_ledger(&mut vault, 500_000, 0);
    let assets = env.redeem(&mut vault, shares);
    assert_eq!(assets.value(), 500_000);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.total_assets(&env.registry), 0);
    destroy(assets);
    destroy(vault);
    env.teardown();
}

#[test]
fun redeeming_the_whole_supply_never_pays_more_than_total_assets() {
    let (mut env, mut vault) = setup_vault(config());
    let alice_shares = env.deposit(&mut vault, 1_000_000);
    env.set_ledger(&mut vault, 1_500_000, 0);
    env.scenario.next_tx(BOB);
    let bob_shares = env.deposit(&mut vault, 600_000);
    assert_eq!(bob_shares.value(), 400_000);
    let total_before = vault.total_assets(&env.registry);
    assert_eq!(total_before, 2_100_000);

    let bob_assets = env.redeem(&mut vault, bob_shares);
    env.scenario.next_tx(ALICE);
    let alice_assets = env.redeem(&mut vault, alice_shares);
    assert_eq!(vault.total_supply(), 0);
    let paid = (alice_assets.value() as u128) + (bob_assets.value() as u128);
    assert!(paid <= total_before);
    assert_eq!(vault.total_assets(&env.registry), total_before - paid);
    destroy(alice_assets);
    destroy(bob_assets);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_after_a_loss_moves_no_value_between_holders() {
    let (mut env, mut vault) = setup_vault(config());
    let alice_shares = env.deposit(&mut vault, 1_000_000);
    // 800,000 was deployed and marked down to 300,000: one share is worth half a unit.
    env.set_ledger(&mut vault, 200_000, 300_000);
    let (alice_before, _) = vault.preview_redemption(&env.registry, 1_000_000, false);
    assert_eq!(alice_before, 500_000);

    env.scenario.next_tx(BOB);
    let bob_shares = env.deposit(&mut vault, 100_000);
    assert_eq!(bob_shares.value(), 200_000);
    let (alice_after, _) = vault.preview_redemption(&env.registry, 1_000_000, false);
    let (bob_value, _) = vault.preview_redemption(&env.registry, 200_000, false);
    assert_eq!(alice_after, alice_before);
    assert_eq!(bob_value, 100_000);
    destroy(alice_shares);
    destroy(bob_shares);
    destroy(vault);
    env.teardown();
}

// === Authorization ===

#[test]
fun owner_and_operator_each_get_their_own_authorization() {
    let (mut env, vault) = setup_vault(config());
    env.scenario.next_tx(OWNER);
    let owner: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    assert_eq!(owner.addr(), OWNER);
    env.scenario.next_tx(OPERATOR);
    let operator: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    assert_eq!(operator.addr(), OPERATOR);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun holder_cannot_get_owner_authorization() {
    let (mut env, vault) = setup_vault(config());
    let _auth: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun operator_cannot_get_owner_authorization() {
    let (mut env, vault) = setup_vault(config());
    env.scenario.next_tx(OPERATOR);
    let _auth: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun holder_cannot_get_operator_authorization() {
    let (mut env, vault) = setup_vault(config());
    let _auth: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun owner_cannot_get_operator_authorization() {
    let (mut env, vault) = setup_vault(config());
    env.scenario.next_tx(OWNER);
    let _auth: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun authorization_through_a_retired_version_is_rejected() {
    let (mut env, vault) = setup_vault(config());
    env.retire_current_version();
    let _auth = env.owner_auth(&vault);
    abort
}

// === Operator management ===

#[test]
fun owner_grants_the_operator_role_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.grant_operator(&env.registry, &auth, BOB);
    assert!(vault.roles().has_role<OperatorRole>(BOB));
    assert!(vault.roles().has_role<OperatorRole>(OPERATOR));
    assert_eq!(
        event::events_by_type<RoleGranted>(),
        vector[
            events::role_granted_for_testing(
                object::id(&vault),
                type_name::with_original_ids<OperatorRole>(),
                BOB,
            ),
        ],
    );

    env.scenario.next_tx(BOB);
    let operator: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    assert_eq!(operator.addr(), BOB);
    destroy(vault);
    env.teardown();
}

#[test]
fun granting_the_operator_role_again_changes_nothing_and_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.grant_operator(&env.registry, &auth, OPERATOR);
    assert!(vault.roles().has_role<OperatorRole>(OPERATOR));
    assert_eq!(event::events_by_type<RoleGranted>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_address_cannot_be_granted_the_operator_role() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.grant_operator(&env.registry, &auth, @0x0);
    abort
}

#[test]
fun owner_revokes_the_operator_role_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.revoke_operator(&env.registry, &auth, OPERATOR);
    assert!(!vault.roles().has_role<OperatorRole>(OPERATOR));
    assert_eq!(
        event::events_by_type<RoleRevoked>(),
        vector[
            events::role_revoked_for_testing(
                object::id(&vault),
                type_name::with_original_ids<OperatorRole>(),
                OPERATOR,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun revoked_operator_cannot_get_authorization() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.revoke_operator(&env.registry, &auth, OPERATOR);
    env.scenario.next_tx(OPERATOR);
    let _auth: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test]
fun revoking_an_address_without_the_role_changes_nothing_and_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.revoke_operator(&env.registry, &auth, BOB);
    assert!(vault.roles().has_role<OperatorRole>(OPERATOR));
    assert_eq!(event::events_by_type<RoleRevoked>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun last_operator_can_be_revoked_and_the_role_granted_again() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.revoke_operator(&env.registry, &auth, OPERATOR);
    assert!(!vault.roles().has_role<OperatorRole>(OPERATOR));

    vault.grant_operator(&env.registry, &auth, OPERATOR);
    env.scenario.next_tx(OPERATOR);
    let operator: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    assert_eq!(operator.addr(), OPERATOR);
    destroy(vault);
    env.teardown();
}

#[test]
fun second_operator_moves_capital() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    vault.grant_operator(&env.registry, &auth, BOB);

    env.scenario.next_tx(BOB);
    let operator: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    vault.operator_withdraw(&env.registry, &env.deny_list, &operator, SUBACCOUNT, 600_000);
    let payment = coin::mint_for_testing<TEST_ASSET>(250_000, env.scenario.ctx());
    vault.operator_deposit(&env.registry, payment, &operator);
    assert_eq!(vault.idle_assets(), 650_000);
    assert_eq!(vault.deployed_aum(), 350_000);
    destroy(vault);
    env.teardown();
}

#[test]
fun authorization_issued_before_a_revocation_stays_usable_in_the_same_transaction() {
    let (mut env, mut vault) = setup_deployed(600_000);
    let owner = env.owner_auth(&vault);
    vault.grant_operator(&env.registry, &owner, OWNER);

    // One transaction of the Owner, who is also an Operator.
    env.scenario.next_tx(OWNER);
    let operator: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    let owner: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    vault.revoke_operator(&env.registry, &owner, OWNER);
    assert!(!vault.roles().has_role<OperatorRole>(OWNER));
    vault.operator_update_aum(&env.registry, &operator, 630_000, &env.clock);
    assert_eq!(vault.deployed_aum(), 630_000);
    destroy(vault);
    env.teardown();
}

#[test]
fun operators_can_be_granted_and_revoked_while_paused() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    let auth = env.owner_auth(&vault);
    vault.grant_operator(&env.registry, &auth, BOB);
    vault.revoke_operator(&env.registry, &auth, OPERATOR);
    assert!(vault.roles().has_role<OperatorRole>(BOB));
    assert!(!vault.roles().has_role<OperatorRole>(OPERATOR));
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun granting_the_operator_role_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.grant_operator(&env.registry, &auth, BOB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun revoking_the_operator_role_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.revoke_operator(&env.registry, &auth, OPERATOR);
    abort
}

// === Pauser management ===

#[test]
fun owner_grants_the_pauser_role_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.grant_pauser(&env.registry, &auth, PAUSER);
    assert!(vault.roles().has_role<PauserRole>(PAUSER));
    assert!(!vault.roles().has_role<OperatorRole>(PAUSER));
    assert_eq!(
        event::events_by_type<RoleGranted>(),
        vector[
            events::role_granted_for_testing(
                object::id(&vault),
                type_name::with_original_ids<PauserRole>(),
                PAUSER,
            ),
        ],
    );

    env.scenario.next_tx(OWNER);
    vault.grant_pauser(&env.registry, &auth, PAUSER);
    assert_eq!(event::events_by_type<RoleGranted>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_address_cannot_be_granted_the_pauser_role() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.grant_pauser(&env.registry, &auth, @0x0);
    abort
}

#[test]
fun owner_revokes_the_pauser_role_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let _pauser = env.pauser_auth(&mut vault);
    let auth = env.owner_auth(&vault);
    vault.revoke_pauser(&env.registry, &auth, PAUSER);
    assert!(!vault.roles().has_role<PauserRole>(PAUSER));
    assert_eq!(
        event::events_by_type<RoleRevoked>(),
        vector[
            events::role_revoked_for_testing(
                object::id(&vault),
                type_name::with_original_ids<PauserRole>(),
                PAUSER,
            ),
        ],
    );

    env.scenario.next_tx(OWNER);
    vault.revoke_pauser(&env.registry, &auth, PAUSER);
    assert_eq!(event::events_by_type<RoleRevoked>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun revoked_pauser_cannot_get_authorization() {
    let (mut env, mut vault) = setup_vault(config());
    let _pauser = env.pauser_auth(&mut vault);
    let auth = env.owner_auth(&vault);
    vault.revoke_pauser(&env.registry, &auth, PAUSER);
    env.scenario.next_tx(PAUSER);
    let _auth: Auth<TEST_SHARE, PauserRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun owner_cannot_get_pauser_authorization() {
    let (mut env, vault) = setup_vault(config());
    env.scenario.next_tx(OWNER);
    let _auth: Auth<TEST_SHARE, PauserRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun granting_the_pauser_role_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.grant_pauser(&env.registry, &auth, PAUSER);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun revoking_the_pauser_role_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _pauser = env.pauser_auth(&mut vault);
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.revoke_pauser(&env.registry, &auth, PAUSER);
    abort
}

// === Owner handover ===

/// The Owner nominates `nominee` at the current test time; ALICE is the next sender.
fun owner_nominates(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>, nominee: address) {
    let auth = env.owner_auth(vault);
    vault.nominate_owner(&env.registry, &auth, nominee, &env.clock);
    env.scenario.next_tx(ALICE);
}

/// `nominee` accepts ownership at the current test time and stays the sender.
fun accepts_ownership(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>, nominee: address) {
    env.scenario.next_tx(nominee);
    vault.accept_owner(&env.registry, &env.clock, env.scenario.ctx());
}

#[test]
fun nomination_records_the_nominee_and_a_24_hour_deadline_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.nominate_owner(&env.registry, &auth, BOB, &env.clock);

    let nomination = vault.roles().pending_owner().destroy_some();
    assert_eq!(nomination.nominee(), BOB);
    assert_eq!(nomination.expires_at_ms(), START_MS + MS_PER_DAY);
    // The Owner does not change until the nominee accepts.
    assert_eq!(vault.roles().owner(), option::some(OWNER));
    assert_eq!(
        event::events_by_type<OwnerNominated<TEST_ASSET, TEST_SHARE>>(),
        vector[events::owner_nominated_for_testing(object::id(&vault), BOB, START_MS + MS_PER_DAY)],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun nominee_accepts_at_the_deadline_and_becomes_the_owner() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.advance_to(MS_PER_DAY);
    env.accepts_ownership(&mut vault, BOB);

    assert_eq!(vault.roles().owner(), option::some(BOB));
    assert!(vault.roles().pending_owner().is_none());
    assert_eq!(
        event::events_by_type<OwnerAccepted<TEST_ASSET, TEST_SHARE>>(),
        vector[events::owner_accepted_for_testing(object::id(&vault), OWNER, BOB)],
    );
    let owner: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    assert_eq!(owner.addr(), BOB);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = roles::ENominationExpired, location = roles)]
fun acceptance_one_millisecond_after_the_deadline_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.advance_to(MS_PER_DAY + 1);
    env.accepts_ownership(&mut vault, BOB);
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun previous_owner_cannot_get_authorization_after_the_handover() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.accepts_ownership(&mut vault, BOB);
    env.scenario.next_tx(OWNER);
    let _auth: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = roles::ENotNominee, location = roles)]
fun acceptance_by_another_address_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.accepts_ownership(&mut vault, CAROL);
    abort
}

#[test, expected_failure(abort_code = roles::ENoNomination, location = roles)]
fun acceptance_without_a_nomination_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.accepts_ownership(&mut vault, BOB);
    abort
}

#[test]
fun new_nomination_replaces_the_pending_one_and_restarts_the_deadline() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.advance_to(MS_PER_DAY / 2);
    let auth = env.owner_auth(&vault);
    vault.nominate_owner(&env.registry, &auth, CAROL, &env.clock);

    let nomination = vault.roles().pending_owner().destroy_some();
    assert_eq!(nomination.nominee(), CAROL);
    assert_eq!(nomination.expires_at_ms(), START_MS + MS_PER_DAY / 2 + MS_PER_DAY);
    // Only the new nomination is announced; the replaced one gets no cancellation event.
    assert_eq!(event::events_by_type<OwnerNominated<TEST_ASSET, TEST_SHARE>>().length(), 1);
    assert_eq!(
        event::events_by_type<OwnerNominationCancelled<TEST_ASSET, TEST_SHARE>>().length(),
        0,
    );
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = roles::ENotNominee, location = roles)]
fun replaced_nominee_cannot_accept() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.owner_nominates(&mut vault, CAROL);
    env.accepts_ownership(&mut vault, BOB);
    abort
}

#[test]
fun owner_cancels_a_nomination_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    let auth = env.owner_auth(&vault);
    vault.cancel_owner_nomination(&env.registry, &auth);

    assert!(vault.roles().pending_owner().is_none());
    assert_eq!(vault.roles().owner(), option::some(OWNER));
    assert_eq!(
        event::events_by_type<OwnerNominationCancelled<TEST_ASSET, TEST_SHARE>>(),
        vector[events::owner_nomination_cancelled_for_testing(object::id(&vault), BOB)],
    );
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = roles::ENoNomination, location = roles)]
fun cancelled_nominee_cannot_accept() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    let auth = env.owner_auth(&vault);
    vault.cancel_owner_nomination(&env.registry, &auth);
    env.accepts_ownership(&mut vault, BOB);
    abort
}

#[test]
fun expired_nomination_can_be_cancelled() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.advance_to(2 * MS_PER_DAY);
    // The expired nomination stays in place until it is cancelled or replaced.
    assert!(vault.roles().pending_owner().is_some());
    let auth = env.owner_auth(&vault);
    vault.cancel_owner_nomination(&env.registry, &auth);
    assert!(vault.roles().pending_owner().is_none());
    assert_eq!(
        event::events_by_type<OwnerNominationCancelled<TEST_ASSET, TEST_SHARE>>(),
        vector[events::owner_nomination_cancelled_for_testing(object::id(&vault), BOB)],
    );
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = roles::ENoNomination, location = roles)]
fun cancellation_without_a_nomination_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.cancel_owner_nomination(&env.registry, &auth);
    abort
}

#[test, expected_failure(abort_code = roles::EAlreadyOwner, location = roles)]
fun owner_cannot_nominate_itself() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, OWNER);
    abort
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_address_cannot_be_nominated() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, @0x0);
    abort
}

#[test]
fun handover_leaves_the_operator_role_of_both_addresses_alone() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.grant_operator(&env.registry, &auth, OWNER);
    env.owner_nominates(&mut vault, BOB);
    env.accepts_ownership(&mut vault, BOB);

    // The previous Owner is still an Operator; the new Owner did not become one.
    assert!(vault.roles().has_role<OperatorRole>(OWNER));
    assert!(!vault.roles().has_role<OperatorRole>(BOB));
    assert!(!vault.roles().has_role<OwnerRole>(OWNER));
    destroy(vault);
    env.teardown();
}

#[test]
fun operator_can_be_nominated_and_holds_both_roles_after_accepting() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, OPERATOR);
    env.accepts_ownership(&mut vault, OPERATOR);
    assert_eq!(vault.roles().owner(), option::some(OPERATOR));
    assert!(vault.roles().has_role<OperatorRole>(OPERATOR));
    let owner: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    let operator: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    assert_eq!(owner.addr(), operator.addr());
    destroy(vault);
    env.teardown();
}

#[test]
fun new_owner_executes_a_fee_change_the_previous_owner_scheduled() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.schedule_management_fee_change(&env.registry, &auth, 300, &env.clock);
    env.owner_nominates(&mut vault, BOB);
    env.accepts_ownership(&mut vault, BOB);

    // The pending change belongs to the vault, not to the address that scheduled it.
    env.advance_to(2 * MS_PER_DAY);
    let auth: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    assert_eq!(vault.fee_state().management_fee_bps(), 300);
    destroy(vault);
    env.teardown();
}

#[test]
fun handover_works_while_paused() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    env.owner_nominates(&mut vault, BOB);
    env.accepts_ownership(&mut vault, BOB);
    assert_eq!(vault.roles().owner(), option::some(BOB));
    assert!(vault.paused());
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun nomination_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.nominate_owner(&env.registry, &auth, BOB, &env.clock);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun cancelling_a_nomination_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.cancel_owner_nomination(&env.registry, &auth);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun acceptance_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_nominates(&mut vault, BOB);
    env.retire_current_version();
    env.accepts_ownership(&mut vault, BOB);
    abort
}

// === Pause ===

#[test]
fun owner_pauses_and_unpauses_with_one_event_each() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.pause(&env.registry, &auth);
    assert!(vault.paused());
    assert_eq!(event::events_by_type<Paused<TEST_ASSET, TEST_SHARE>>().length(), 1);

    env.scenario.next_tx(OWNER);
    vault.unpause(&env.registry, &auth);
    assert!(!vault.paused());
    assert_eq!(event::events_by_type<Unpaused<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    env.teardown();
}

#[test]
fun repeated_pause_and_unpause_change_nothing_and_emit_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.unpause(&env.registry, &auth);
    assert!(!vault.paused());
    assert_eq!(event::events_by_type<Unpaused<TEST_ASSET, TEST_SHARE>>().length(), 0);
    vault.pause(&env.registry, &auth);

    env.scenario.next_tx(OWNER);
    vault.pause(&env.registry, &auth);
    assert!(vault.paused());
    assert_eq!(event::events_by_type<Paused<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun pauser_pauses_with_one_event_and_the_owner_unpauses() {
    let (mut env, mut vault) = setup_vault(config());
    let pauser = env.pauser_auth(&mut vault);
    vault.pause(&env.registry, &pauser);
    assert!(vault.paused());
    assert_eq!(event::events_by_type<Paused<TEST_ASSET, TEST_SHARE>>().length(), 1);

    env.scenario.next_tx(PAUSER);
    vault.pause(&env.registry, &pauser);
    assert_eq!(event::events_by_type<Paused<TEST_ASSET, TEST_SHARE>>().length(), 0);

    let owner = env.owner_auth(&vault);
    vault.unpause(&env.registry, &owner);
    assert!(!vault.paused());
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun pauser_cannot_get_owner_authorization_to_unpause() {
    let (mut env, mut vault) = setup_vault(config());
    let pauser = env.pauser_auth(&mut vault);
    vault.pause(&env.registry, &pauser);
    env.scenario.next_tx(PAUSER);
    let _auth: Auth<TEST_SHARE, OwnerRole> = vault.auth(&env.registry, env.scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = vault::ENotPauser, location = vault)]
fun operator_cannot_pause() {
    let (mut env, mut vault) = setup_vault(config());
    env.scenario.next_tx(OPERATOR);
    let operator: Auth<TEST_SHARE, OperatorRole> = vault.auth(&env.registry, env.scenario.ctx());
    vault.pause(&env.registry, &operator);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun pause_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.pause(&env.registry, &auth);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun unpause_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.pause(&env.registry, &auth);
    env.retire_current_version();
    vault.unpause(&env.registry, &auth);
    abort
}

// === Queue attachment ===

#[test]
fun owner_attaches_and_detaches_the_queue_with_one_event_each() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.attach_withdrawal_queue(&env.registry, &auth);
    assert!(vault.queue_attached());
    assert_eq!(event::events_by_type<QueueAttached<TEST_ASSET, TEST_SHARE>>().length(), 1);

    env.scenario.next_tx(OWNER);
    vault.detach_withdrawal_queue(&env.registry, &auth);
    assert!(!vault.queue_attached());
    assert_eq!(event::events_by_type<QueueDetached<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    env.teardown();
}

#[test]
fun repeated_attach_and_detach_change_nothing_and_emit_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.detach_withdrawal_queue(&env.registry, &auth);
    assert!(!vault.queue_attached());
    assert_eq!(event::events_by_type<QueueDetached<TEST_ASSET, TEST_SHARE>>().length(), 0);
    vault.attach_withdrawal_queue(&env.registry, &auth);

    env.scenario.next_tx(OWNER);
    vault.attach_withdrawal_queue(&env.registry, &auth);
    assert!(vault.queue_attached());
    assert_eq!(event::events_by_type<QueueAttached<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun attach_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.attach_withdrawal_queue(&env.registry, &auth);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun detach_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.attach_withdrawal_queue(&env.registry, &auth);
    env.retire_current_version();
    vault.detach_withdrawal_queue(&env.registry, &auth);
    abort
}

// === Withdrawal request ===

#[test]
fun request_escrows_shares_and_counts_them_in_the_queue() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 7);
    let vault_id = object::id(&vault);
    assert_eq!(object::id_address(&request), vault_id.derive_withdrawal_address(ALICE, 7));
    assert_eq!(request.vault_id(), vault_id);
    assert_eq!(request.owner(), ALICE);
    assert_eq!(request.request_id(), 7);
    assert_eq!(request.shares(), 400_000);
    assert_eq!(request.payout(), PAYOUT);
    assert_eq!(request.finalizer(), option::none());
    assert_eq!(request.eligible_at_ms(), START_MS + MS_PER_DAY);
    assert_eq!(request.expires_at_ms(), option::some(START_MS + 8 * MS_PER_DAY));
    assert_eq!(vault.pending_requests(), 1);
    assert_eq!(vault.pending_shares(), 400_000);
    // Escrowed shares stay in supply, and the ledger does not move.
    assert_eq!(vault.total_supply(), 1_000_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    assert_eq!(
        event::events_by_type<WithdrawalRequested<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_requested_for_testing(
                vault_id,
                object::id(&request),
                7,
                ALICE,
                PAYOUT,
                option::none(),
                400_000,
                START_MS + MS_PER_DAY,
                option::some(START_MS + 8 * MS_PER_DAY),
                1_000_000,
                1_000_000,
            ),
        ],
    );
    destroy(request);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun each_request_adds_to_both_queue_counters() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let first = shares.split(400_000, env.scenario.ctx());
    let second = shares.split(250_000, env.scenario.ctx());
    let first = env.request(&mut vault, first, 1);
    let second = env.request(&mut vault, second, 2);
    assert_eq!(vault.pending_requests(), 2);
    assert_eq!(vault.pending_shares(), 650_000);
    destroy(first);
    destroy(second);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun request_event_carries_a_named_finalizer_and_a_payout_equal_to_the_owner() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 3, ALICE, option::some(CAROL));
    assert_eq!(
        event::events_by_type<WithdrawalRequested<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_requested_for_testing(
                object::id(&vault),
                object::id(&request),
                3,
                ALICE,
                ALICE,
                option::some(CAROL),
                1_000_000,
                START_MS + MS_PER_DAY,
                option::some(START_MS + 8 * MS_PER_DAY),
                1_000_000,
                1_000_000,
            ),
        ],
    );
    destroy(request);
    destroy(vault);
    env.teardown();
}

#[test]
fun different_owners_may_use_the_same_request_id() {
    let (mut env, mut vault, alice_shares) = setup_queue(config());
    let alice_request = env.request(&mut vault, alice_shares, 7);
    env.scenario.next_tx(BOB);
    let bob_shares = env.deposit(&mut vault, 500_000);
    let bob_request = env.request(&mut vault, bob_shares, 7);
    assert_eq!(bob_request.owner(), BOB);
    assert_eq!(vault.pending_requests(), 2);
    destroy(alice_request);
    destroy(bob_request);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPaused, location = vault)]
fun request_while_paused_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    env.owner_pauses(&mut vault);
    let _request = env.request(&mut vault, shares, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EQueueNotAttached, location = vault)]
fun request_without_an_attached_queue_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    let _request = env.request(&mut vault, shares, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EQueueNotAttached, location = vault)]
fun request_after_the_queue_is_detached_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    env.owner_detaches_queue(&mut vault);
    let _request = env.request(&mut vault, shares, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EEmptyRequest, location = vault)]
fun request_of_an_empty_coin_is_rejected() {
    let (mut env, mut vault, _shares) = setup_queue(config());
    let empty = coin::zero<TEST_SHARE>(env.scenario.ctx());
    let _request = env.request(&mut vault, empty, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidPayout, location = vault)]
fun request_paying_the_zero_address_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let _request = env.request_to(&mut vault, shares, 1, @0x0, option::none());
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidPayout, location = vault)]
fun request_paying_the_vault_itself_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let payout = object::id_address(&vault);
    let _request = env.request_to(&mut vault, shares, 1, payout, option::none());
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidPayout, location = vault)]
fun request_paying_the_registry_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let payout = object::id_address(&env.registry);
    let _request = env.request_to(&mut vault, shares, 1, payout, option::none());
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidPayout, location = vault)]
fun request_paying_its_own_request_object_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    // Finalization deletes the request, so nothing could ever withdraw from its address.
    let payout = object::id(&vault).derive_withdrawal_address(ALICE, 9);
    let _request = env.request_to(&mut vault, shares, 9, payout, option::none());
    abort
}

#[test]
fun request_at_the_gross_cap_succeeds() {
    let mut config = config();
    config.max_withdrawal_amount = 500_000;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    let part = shares.split(500_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    assert_eq!(request.shares(), 500_000);
    destroy(request);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EAboveMaxWithdrawal, location = vault)]
fun request_over_the_gross_cap_is_rejected() {
    let mut config = config();
    config.max_withdrawal_amount = 500_000;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    let part = shares.split(500_001, env.scenario.ctx());
    let _request = env.request(&mut vault, part, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EAboveMaxWithdrawal, location = vault)]
fun request_cap_counts_asset_value_not_the_number_of_shares() {
    let mut config = config();
    config.max_withdrawal_amount = 500_000;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    // After a 1% gain, 500,000 shares are worth 504,995.
    env.set_ledger(&mut vault, 1_000_000, 10_000);
    let part = shares.split(500_000, env.scenario.ctx());
    let _request = env.request(&mut vault, part, 1);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun request_through_a_retired_version_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    env.retire_current_version();
    let _request = env.request(&mut vault, shares, 1);
    abort
}

#[
    test,
    expected_failure(
        abort_code = derived_object::EObjectAlreadyExists,
        location = derived_object,
    ),
]
fun request_id_cannot_be_reused_after_cancellation() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 7);
    let shares = env.cancel(&mut vault, request);
    let _request = env.request(&mut vault, shares, 7);
    abort
}

// === Cancellation ===

#[test]
fun request_owner_cancels_and_gets_the_escrowed_shares_back() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    let request_id = object::id(&request);

    env.scenario.next_tx(ALICE);
    let returned = env.cancel(&mut vault, request);
    assert_eq!(returned.value(), 400_000);
    assert_eq!(vault.pending_requests(), 0);
    assert_eq!(vault.pending_shares(), 0);
    assert_eq!(vault.total_supply(), 1_000_000);
    assert_eq!(
        event::events_by_type<WithdrawalCancelled<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_cancelled_for_testing(
                object::id(&vault),
                request_id,
                ALICE,
                400_000,
                1_000_000,
                1_000_000,
            ),
        ],
    );
    destroy(returned);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotRequestOwner, location = vault)]
fun stranger_cannot_cancel() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.scenario.next_tx(BOB);
    let _shares = env.cancel(&mut vault, request);
    abort
}

#[test, expected_failure(abort_code = vault::ENotRequestOwner, location = vault)]
fun named_finalizer_cannot_cancel() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.scenario.next_tx(CAROL);
    let _shares = env.cancel(&mut vault, request);
    abort
}

#[test]
fun cancellation_works_when_a_finalizer_is_named() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    let returned = env.cancel(&mut vault, request);
    assert_eq!(returned.value(), 1_000_000);
    assert_eq!(vault.pending_requests(), 0);
    destroy(returned);
    destroy(vault);
    env.teardown();
}

#[test]
fun cancellation_works_while_paused() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.owner_pauses(&mut vault);
    let returned = env.cancel(&mut vault, request);
    assert_eq!(returned.value(), 1_000_000);
    destroy(returned);
    destroy(vault);
    env.teardown();
}

#[test]
fun cancellation_works_in_a_vault_that_lost_everything() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.set_ledger(&mut vault, 0, 0);
    // Finalization has no price to pay at; the shares can still be taken back.
    let returned = env.cancel(&mut vault, request);
    assert_eq!(returned.value(), 1_000_000);
    assert_eq!(vault.pending_requests(), 0);
    assert_eq!(vault.pending_shares(), 0);
    destroy(returned);
    destroy(vault);
    env.teardown();
}

#[test]
fun cancellation_works_after_expiry() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(30 * MS_PER_DAY);
    let returned = env.cancel(&mut vault, request);
    assert_eq!(returned.value(), 1_000_000);
    destroy(returned);
    destroy(vault);
    env.teardown();
}

#[test]
fun cancellation_works_after_the_queue_is_detached() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.owner_detaches_queue(&mut vault);
    let returned = env.cancel(&mut vault, request);
    assert_eq!(returned.value(), 1_000_000);
    destroy(returned);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun cancellation_through_a_retired_version_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.retire_current_version();
    let _shares = env.cancel(&mut vault, request);
    abort
}

// === Finalization ===

#[test]
fun finalization_pays_the_current_price_to_the_payout_without_a_fee() {
    let mut config = config();
    config.instant_redemption_fee_bps = 50;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    let request_id = object::id(&request);
    // A gain of 500,000 is reported during the cooldown: one share is worth 1.5.
    env.set_ledger(&mut vault, 1_200_000, 300_000);
    env.advance_to(MS_PER_DAY);

    env.scenario.next_tx(ALICE);
    env.finalize(&mut vault, request);
    assert_eq!(vault.idle_assets(), 600_000);
    assert_eq!(vault.total_assets(&env.registry), 900_000);
    assert_eq!(vault.total_supply(), 600_000);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.pending_requests(), 0);
    assert_eq!(vault.pending_shares(), 0);
    assert_eq!(
        event::events_by_type<WithdrawalFinalized<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_finalized_for_testing(
                object::id(&vault),
                request_id,
                ALICE,
                PAYOUT,
                400_000,
                600_000,
                900_000,
                600_000,
            ),
        ],
    );
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotEligibleYet, location = vault)]
fun finalization_one_millisecond_before_the_cooldown_ends_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_DAY - 1);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun finalization_one_millisecond_before_expiry_succeeds() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(8 * MS_PER_DAY - 1);
    env.finalize(&mut vault, request);
    assert_eq!(vault.total_supply(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ERequestExpired, location = vault)]
fun finalization_at_expiry_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(8 * MS_PER_DAY);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun request_with_a_zero_window_never_expires() {
    let mut config = config();
    config.fulfillment_window_ms = 0;
    let (mut env, mut vault, shares) = setup_queue(config);
    let request = env.request(&mut vault, shares, 1);
    assert_eq!(request.expires_at_ms(), option::none());
    env.advance_to(365 * MS_PER_DAY);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun named_finalizer_finalizes() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    assert_eq!(request.finalizer(), option::some(CAROL));
    env.advance_to(MS_PER_DAY);
    env.scenario.next_tx(CAROL);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun request_owner_finalizes_even_when_a_finalizer_is_named() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(MS_PER_DAY);
    env.scenario.next_tx(ALICE);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotFinalizer, location = vault)]
fun stranger_cannot_finalize_when_a_finalizer_is_named() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(MS_PER_DAY);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    abort
}

// A named finalizer keeps the exclusive right for one day after eligibility. After that the
// request is open to anyone, so that it cannot be held as a standing option to leave.

#[test, expected_failure(abort_code = vault::ENotFinalizer, location = vault)]
fun stranger_cannot_finalize_one_millisecond_before_the_finalizer_term_ends() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(2 * MS_PER_DAY - 1);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    abort
}

#[test, expected_failure(abort_code = vault::ENotFinalizer, location = vault)]
fun stranger_before_eligibility_is_refused_as_a_stranger() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    // Not eligible yet either; the caller learns first that the request is not theirs.
    env.advance_to(MS_PER_HOUR);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun anyone_finalizes_once_the_finalizer_term_has_ended() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    // Eligible after one day; the finalizer's term lasts one more.
    env.advance_to(2 * MS_PER_DAY);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    env.scenario.next_tx(BOB);
    assert_eq!(ts::settled_balance<TEST_ASSET>(PAYOUT), 1_000_000);
    assert_eq!(ts::settled_balance<TEST_ASSET>(BOB), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotFinalizer, location = vault)]
fun finalizer_term_of_an_expedited_request_runs_from_the_expedition() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    env.advance_to(MS_PER_HOUR + MS_PER_DAY - 1);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun anyone_finalizes_an_expedited_request_a_day_after_the_expedition() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    env.advance_to(MS_PER_HOUR + MS_PER_DAY);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ERequestExpired, location = vault)]
fun expired_request_stays_closed_after_the_finalizer_term() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(8 * MS_PER_DAY);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    abort
}

#[test, expected_failure(abort_code = vault::ERequestExpired, location = vault)]
fun window_shorter_than_the_finalizer_term_never_opens_the_request_to_others() {
    let mut config = config();
    config.fulfillment_window_ms = MS_PER_HOUR;
    let (mut env, mut vault, shares) = setup_queue(config);
    let request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(2 * MS_PER_DAY);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun checked_finalization_at_its_minimum_output_succeeds() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_DAY);
    env.finalize_checked(&mut vault, request, 1_000_000);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ESlippageExceeded, location = vault)]
fun checked_finalization_below_its_minimum_output_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_DAY);
    env.finalize_checked(&mut vault, request, 1_000_001);
    abort
}

#[test, expected_failure(abort_code = vault::ESlippageExceeded, location = vault)]
fun checked_finalization_that_pays_nothing_reports_slippage_first() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(1, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    // After a deep loss ten shares are worth one asset unit.
    env.set_ledger(&mut vault, 100_000, 0);
    env.advance_to(MS_PER_DAY);
    env.finalize_checked(&mut vault, request, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EWrongVault, location = vault)]
fun request_of_another_vault_cannot_be_finalized() {
    let (mut env, mut vault, _shares) = setup_queue(config());
    let stray = env.stray_request();
    env.finalize(&mut vault, stray);
    abort
}

#[test, expected_failure(abort_code = vault::EWrongVault, location = vault)]
fun request_of_another_vault_cannot_be_cancelled() {
    let (mut env, mut vault, _shares) = setup_queue(config());
    let stray = env.stray_request();
    let _shares = env.cancel(&mut vault, stray);
    abort
}

#[test, expected_failure(abort_code = vault::EWrongVault, location = vault)]
fun request_of_another_vault_cannot_be_expedited() {
    let (mut env, mut vault, _shares) = setup_queue(config());
    let mut stray = env.stray_request();
    env.operator_expedites(&vault, &mut stray);
    abort
}

#[test]
fun anyone_finalizes_when_no_finalizer_is_named_and_the_payout_address_is_paid() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    let request_id = object::id(&request);
    env.advance_to(MS_PER_DAY);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    assert_eq!(
        event::events_by_type<WithdrawalFinalized<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_finalized_for_testing(
                object::id(&vault),
                request_id,
                ALICE,
                PAYOUT,
                1_000_000,
                1_000_000,
                0,
                0,
            ),
        ],
    );
    // The assets reach the payout address, not the request owner or the caller.
    env.scenario.next_tx(BOB);
    assert_eq!(ts::settled_balance<TEST_ASSET>(PAYOUT), 1_000_000);
    assert_eq!(ts::settled_balance<TEST_ASSET>(ALICE), 0);
    assert_eq!(ts::settled_balance<TEST_ASSET>(BOB), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun shared_request_is_taken_back_and_finalized() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    let request_id = object::id(&request);
    request.share();
    env.advance_to(MS_PER_DAY);
    env.scenario.next_tx(BOB);
    let request = env.scenario.take_shared_by_id<WithdrawalRequest<TEST_SHARE>>(request_id);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    assert_eq!(vault.total_supply(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ERequestExpired, location = vault)]
fun request_eligible_before_a_pause_expires_during_it() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_DAY);
    env.owner_pauses(&mut vault);
    // The pause outlasts the 7-day window; the time is not given back.
    env.advance_to(8 * MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    vault.unpause(&env.registry, &auth);
    env.scenario.next_tx(ALICE);
    env.finalize(&mut vault, request);
    abort
}

#[test, expected_failure(abort_code = vault::EPaused, location = vault)]
fun finalization_while_paused_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_DAY);
    env.owner_pauses(&mut vault);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun finalization_at_the_gross_cap_succeeds() {
    let mut config = config();
    config.max_withdrawal_amount = 500_000;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    let part = shares.split(500_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    assert_eq!(vault.idle_assets(), 500_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EAboveMaxWithdrawal, location = vault)]
fun finalization_is_rejected_when_a_price_rise_lifts_gross_over_the_cap() {
    let mut config = config();
    config.max_withdrawal_amount = 500_000;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    let part = shares.split(500_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    // A 1% gain during the cooldown lifts the request's value to 504,995.
    env.set_ledger(&mut vault, 1_000_000, 10_000);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    abort
}

#[test, expected_failure(abort_code = vault::EZeroAssets, location = vault)]
fun finalization_that_would_pay_nothing_is_rejected() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(1, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    // After a deep loss ten shares are worth one asset unit.
    env.set_ledger(&mut vault, 100_000, 0);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun finalization_that_takes_all_idle_capital_succeeds() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    env.set_ledger(&mut vault, 400_000, 600_000);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    assert_eq!(vault.idle_assets(), 0);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EInsufficientLiquidity, location = vault)]
fun finalization_one_unit_beyond_idle_capital_is_rejected() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    env.set_ledger(&mut vault, 399_999, 600_001);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun finalization_through_a_retired_version_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_DAY);
    env.retire_current_version();
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun finalization_still_works_after_the_queue_is_detached() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.owner_detaches_queue(&mut vault);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    assert_eq!(vault.total_supply(), 0);
    destroy(vault);
    env.teardown();
}

#[
    test,
    expected_failure(
        abort_code = derived_object::EObjectAlreadyExists,
        location = derived_object,
    ),
]
fun request_id_cannot_be_reused_after_finalization() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 7);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    let _request = env.request(&mut vault, shares, 7);
    abort
}

#[test]
fun queue_counters_follow_each_request_as_it_leaves() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let first = shares.split(400_000, env.scenario.ctx());
    let second = shares.split(250_000, env.scenario.ctx());
    let third = shares.split(100_000, env.scenario.ctx());
    let first = env.request(&mut vault, first, 1);
    let second = env.request(&mut vault, second, 2);
    let third = env.request(&mut vault, third, 3);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, first);
    assert_eq!(vault.pending_requests(), 2);
    assert_eq!(vault.pending_shares(), 350_000);
    let returned = env.cancel(&mut vault, second);
    assert_eq!(vault.pending_requests(), 1);
    assert_eq!(vault.pending_shares(), 100_000);
    destroy(returned);
    destroy(third);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

// === Expedition ===

/// The Operator brings `request` forward at the current test time; ALICE is the next sender.
fun operator_expedites(
    env: &mut Env,
    vault: &Vault<TEST_ASSET, TEST_SHARE>,
    request: &mut WithdrawalRequest<TEST_SHARE>,
) {
    let auth = env.operator_auth(vault);
    vault.operator_expedite_withdrawal(&env.registry, &auth, request, &env.clock);
    env.scenario.next_tx(ALICE);
}

#[test]
fun operator_expedites_a_request_in_its_cooldown_with_one_event() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    let request_id = object::id(&request);
    env.advance_to(MS_PER_HOUR);
    let auth = env.operator_auth(&vault);
    vault.operator_expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);

    assert_eq!(request.eligible_at_ms(), START_MS + MS_PER_HOUR);
    // The expiry stamped at creation does not move.
    assert_eq!(request.expires_at_ms(), option::some(START_MS + 8 * MS_PER_DAY));
    assert_eq!(
        event::events_by_type<WithdrawalExpedited<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_expedited_for_testing(
                object::id(&vault),
                request_id,
                ALICE,
                START_MS + MS_PER_DAY,
                START_MS + MS_PER_HOUR,
            ),
        ],
    );

    // Anyone may finalize it now, most of a day early.
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_expedites_a_request() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_HOUR);
    let auth = env.owner_auth(&vault);
    vault.expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);
    assert_eq!(request.eligible_at_ms(), START_MS + MS_PER_HOUR);
    assert_eq!(event::events_by_type<WithdrawalExpedited<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(request);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ERequestExpired, location = vault)]
fun expedited_request_still_expires_at_its_original_deadline() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    env.advance_to(8 * MS_PER_DAY);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun expediting_an_eligible_request_changes_nothing_and_emits_nothing() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    // Exactly at eligibility, then well after it: the time never moves later.
    env.advance_to(MS_PER_DAY);
    let auth = env.operator_auth(&vault);
    vault.operator_expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);
    env.advance_to(2 * MS_PER_DAY);
    vault.operator_expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);

    assert_eq!(request.eligible_at_ms(), START_MS + MS_PER_DAY);
    assert_eq!(event::events_by_type<WithdrawalExpedited<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(request);
    destroy(vault);
    env.teardown();
}

#[test]
fun expediting_an_expired_request_changes_nothing() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    env.advance_to(9 * MS_PER_DAY);
    let auth = env.operator_auth(&vault);
    vault.operator_expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);
    assert_eq!(request.eligible_at_ms(), START_MS + MS_PER_DAY);
    assert_eq!(request.expires_at_ms(), option::some(START_MS + 8 * MS_PER_DAY));
    assert_eq!(event::events_by_type<WithdrawalExpedited<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(request);
    destroy(vault);
    env.teardown();
}

#[test]
fun request_in_a_vault_without_a_cooldown_has_nothing_to_expedite() {
    let mut config = config();
    config.cooldown_ms = 0;
    let (mut env, mut vault, shares) = setup_queue(config);
    let mut request = env.request(&mut vault, shares, 1);
    let auth = env.operator_auth(&vault);
    vault.operator_expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);
    assert_eq!(request.eligible_at_ms(), START_MS);
    assert_eq!(event::events_by_type<WithdrawalExpedited<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(request);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotFinalizer, location = vault)]
fun expedition_does_not_let_a_stranger_finalize_for_a_named_finalizer() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    env.scenario.next_tx(BOB);
    env.finalize(&mut vault, request);
    abort
}

#[test, expected_failure(abort_code = vault::ENotFinalizer, location = vault)]
fun operator_who_expedited_cannot_finalize_for_a_named_finalizer() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    env.scenario.next_tx(OPERATOR);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun named_finalizer_finalizes_an_expedited_request() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request_to(&mut vault, shares, 1, PAYOUT, option::some(CAROL));
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    env.scenario.next_tx(CAROL);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun request_can_be_expedited_while_paused() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    env.owner_pauses(&mut vault);
    env.advance_to(MS_PER_HOUR);
    let auth = env.operator_auth(&vault);
    vault.operator_expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);
    assert!(vault.paused());
    assert_eq!(request.eligible_at_ms(), START_MS + MS_PER_HOUR);
    assert_eq!(event::events_by_type<WithdrawalExpedited<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(request);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPaused, location = vault)]
fun expedited_request_cannot_be_finalized_while_paused() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    env.owner_pauses(&mut vault);
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun request_can_be_expedited_and_finalized_after_the_queue_is_detached() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    env.owner_detaches_queue(&mut vault);
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    assert_eq!(request.eligible_at_ms(), START_MS + MS_PER_HOUR);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun expedited_request_can_still_be_cancelled_by_its_owner() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_HOUR);
    env.operator_expedites(&vault, &mut request);
    let returned = env.cancel(&mut vault, request);
    assert_eq!(returned.value(), 1_000_000);
    assert_eq!(vault.pending_requests(), 0);
    destroy(returned);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun operator_expedition_through_a_retired_version_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    let auth = env.operator_auth(&vault);
    env.retire_current_version();
    vault.operator_expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun owner_expedition_through_a_retired_version_is_rejected() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let mut request = env.request(&mut vault, shares, 1);
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.expedite_withdrawal(&env.registry, &auth, &mut request, &env.clock);
    abort
}

// === Limit settings ===

/// The Owner sets the three caps; ALICE is the next sender.
fun owner_updates_limits(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    deposit_cap: u64,
    max_deposit_amount: u64,
    max_withdrawal_amount: u64,
) {
    let auth = env.owner_auth(vault);
    vault.update_limits(
        &env.registry,
        &auth,
        deposit_cap,
        max_deposit_amount,
        max_withdrawal_amount,
    );
    env.scenario.next_tx(ALICE);
}

#[test]
fun owner_updates_the_limits_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_limits(&env.registry, &auth, 5_000_000, 2_000_000, 3_000_000);

    assert_eq!(vault.deposit_cap(), 5_000_000);
    assert_eq!(vault.max_deposit_amount(), 2_000_000);
    assert_eq!(vault.max_withdrawal_amount(), 3_000_000);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(object::id(&vault), b"update_limits".to_string()),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun each_limit_alone_counts_as_a_change() {
    let (mut env, mut vault) = setup_vault(config());
    let max = u64::max_value!();
    let auth = env.owner_auth(&vault);
    vault.update_limits(&env.registry, &auth, max - 1, max, max);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);

    env.scenario.next_tx(OWNER);
    vault.update_limits(&env.registry, &auth, max - 1, max - 1, max);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);

    env.scenario.next_tx(OWNER);
    vault.update_limits(&env.registry, &auth, max - 1, max - 1, max - 1);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_limits_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let max = u64::max_value!();
    let auth = env.owner_auth(&vault);
    vault.update_limits(&env.registry, &auth, max, max, max);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EZeroTransactionLimit, location = vault)]
fun limits_reject_a_zero_deposit_maximum() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_updates_limits(&mut vault, 5_000_000, 0, 3_000_000);
    abort
}

#[test, expected_failure(abort_code = vault::EZeroTransactionLimit, location = vault)]
fun limits_reject_a_zero_withdrawal_maximum() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_updates_limits(&mut vault, 5_000_000, 2_000_000, 0);
    abort
}

#[test]
fun limits_accept_per_transaction_maximums_of_one_and_a_zero_cap() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_updates_limits(&mut vault, 0, 1, 1);
    assert_eq!(vault.deposit_cap(), 0);
    assert_eq!(vault.max_deposit_amount(), 1);
    assert_eq!(vault.max_withdrawal_amount(), 1);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EAboveMaxDeposit, location = vault)]
fun lowered_deposit_maximum_rejects_a_larger_deposit() {
    let (mut env, mut vault) = setup_vault(config());
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, max, 500_000, max);
    destroy(env.deposit(&mut vault, 500_000));
    let _shares = env.deposit(&mut vault, 500_001);
    abort
}

#[test, expected_failure(abort_code = vault::EDepositCapExceeded, location = vault)]
fun lowered_deposit_cap_rejects_a_deposit_over_it() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, 1_200_000, max, max);
    destroy(env.deposit(&mut vault, 200_000));
    let _shares = env.deposit(&mut vault, 1);
    abort
}

/// A pending request keeps the withdrawal cap of its creation, as it keeps its cooldown and
/// fulfillment window (Certora I-05).
#[test]
fun lowered_withdrawal_maximum_does_not_block_a_pending_request() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    assert_eq!(request.max_withdrawal_amount(), u64::max_value!());
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, max, max, 1);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    destroy(shares);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EAboveMaxWithdrawal, location = vault)]
fun lowered_withdrawal_maximum_applies_to_a_later_request() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, max, max, 399_999);
    let part = shares.split(400_000, env.scenario.ctx());
    let _request = env.request(&mut vault, part, 1);
    abort
}

/// A gain after the request can take its value above the cap stamped on it; the Owner can
/// let it through by raising the current cap.
#[test, expected_failure(abort_code = vault::EAboveMaxWithdrawal, location = vault)]
fun a_gain_above_the_stamped_cap_blocks_finalization() {
    let mut config = config();
    config.max_withdrawal_amount = 400_000;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 100_000);
    env.operator_reports(&mut vault, 110_000);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    abort
}

#[test]
fun a_raised_current_cap_lets_a_request_above_its_stamped_cap_finalize() {
    let mut config = config();
    config.max_withdrawal_amount = 400_000;
    let (mut env, mut vault, mut shares) = setup_queue(config);
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 100_000);
    env.operator_reports(&mut vault, 110_000);
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, max, max, 500_000);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    destroy(vault);
    destroy(shares);
    env.teardown();
}

#[test]
fun pending_request_finalizes_once_the_withdrawal_maximum_is_raised_again() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let request = env.request(&mut vault, part, 1);
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, max, max, 399_999);
    env.owner_updates_limits(&mut vault, max, max, 400_000);
    env.advance_to(MS_PER_DAY);
    env.finalize(&mut vault, request);
    assert_eq!(vault.pending_requests(), 0);
    assert_eq!(vault.total_supply(), 600_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_sets_the_minimum_deposit_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_min_deposit(&env.registry, &auth, 150_000);
    assert_eq!(vault.min_deposit(), 150_000);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(object::id(&vault), b"set_min_deposit".to_string()),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_minimum_deposit_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_min_deposit(&env.registry, &auth, 0);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EBelowMinDeposit, location = vault)]
fun raised_minimum_deposit_rejects_a_smaller_deposit() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_min_deposit(&env.registry, &auth, 150_000);
    env.scenario.next_tx(ALICE);
    destroy(env.deposit(&mut vault, 150_000));
    let _shares = env.deposit(&mut vault, 149_999);
    abort
}

#[test, expected_failure(abort_code = vault::EBelowMinDeposit, location = vault)]
fun minimum_deposit_above_the_deposit_maximum_is_accepted_and_refuses_every_deposit() {
    let (mut env, mut vault) = setup_vault(config());
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, max, 500_000, max);
    // The two settings are not checked against each other.
    let auth = env.owner_auth(&vault);
    vault.set_min_deposit(&env.registry, &auth, 600_000);
    env.scenario.next_tx(ALICE);
    let _shares = env.deposit(&mut vault, 500_000);
    abort
}

#[test, expected_failure(abort_code = vault::EAboveMaxDeposit, location = vault)]
fun deposit_at_a_minimum_above_the_deposit_maximum_exceeds_the_maximum() {
    let (mut env, mut vault) = setup_vault(config());
    let max = u64::max_value!();
    env.owner_updates_limits(&mut vault, max, 500_000, max);
    let auth = env.owner_auth(&vault);
    vault.set_min_deposit(&env.registry, &auth, 600_000);
    env.scenario.next_tx(ALICE);
    let _shares = env.deposit(&mut vault, 600_000);
    abort
}

#[test]
fun limits_and_the_minimum_deposit_can_be_set_while_paused() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    let auth = env.owner_auth(&vault);
    vault.update_limits(&env.registry, &auth, 5_000_000, 2_000_000, 3_000_000);
    vault.set_min_deposit(&env.registry, &auth, 150_000);
    assert_eq!(vault.deposit_cap(), 5_000_000);
    assert_eq!(vault.min_deposit(), 150_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun updating_the_limits_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.update_limits(&env.registry, &auth, 5_000_000, 2_000_000, 3_000_000);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun setting_the_minimum_deposit_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.set_min_deposit(&env.registry, &auth, 150_000);
    abort
}

// === Queue timing settings ===

#[test]
fun owner_sets_the_cooldown_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_cooldown(&env.registry, &auth, 3 * MS_PER_DAY);
    assert_eq!(vault.cooldown_ms(), 3 * MS_PER_DAY);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[events::config_updated_for_testing(object::id(&vault), b"set_cooldown".to_string())],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_cooldown_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_cooldown(&env.registry, &auth, MS_PER_DAY);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun cooldown_of_thirty_days_and_of_zero_are_accepted() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_cooldown(&env.registry, &auth, 30 * MS_PER_DAY);
    assert_eq!(vault.cooldown_ms(), 30 * MS_PER_DAY);
    vault.set_cooldown(&env.registry, &auth, 0);
    assert_eq!(vault.cooldown_ms(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ECooldownTooLong, location = vault)]
fun cooldown_above_thirty_days_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_cooldown(&env.registry, &auth, 30 * MS_PER_DAY + 1);
    abort
}

#[test]
fun new_cooldown_applies_only_to_requests_made_after_it() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let first = env.request(&mut vault, part, 1);
    let auth = env.owner_auth(&vault);
    vault.set_cooldown(&env.registry, &auth, 3 * MS_PER_DAY);
    env.scenario.next_tx(ALICE);
    let second = env.request(&mut vault, shares, 2);

    assert_eq!(first.eligible_at_ms(), START_MS + MS_PER_DAY);
    assert_eq!(first.expires_at_ms(), option::some(START_MS + 8 * MS_PER_DAY));
    assert_eq!(second.eligible_at_ms(), START_MS + 3 * MS_PER_DAY);
    assert_eq!(second.expires_at_ms(), option::some(START_MS + 10 * MS_PER_DAY));
    destroy(first);
    destroy(second);
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_sets_the_fulfillment_window_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_fulfillment_window(&env.registry, &auth, 14 * MS_PER_DAY);
    assert_eq!(vault.fulfillment_window_ms(), 14 * MS_PER_DAY);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(
                object::id(&vault),
                b"set_fulfillment_window".to_string(),
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_fulfillment_window_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_fulfillment_window(&env.registry, &auth, 7 * MS_PER_DAY);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun fulfillment_window_of_ninety_days_and_of_zero_are_accepted() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_fulfillment_window(&env.registry, &auth, 90 * MS_PER_DAY);
    assert_eq!(vault.fulfillment_window_ms(), 90 * MS_PER_DAY);
    vault.set_fulfillment_window(&env.registry, &auth, 0);
    assert_eq!(vault.fulfillment_window_ms(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EFulfillmentWindowTooLong, location = vault)]
fun fulfillment_window_above_ninety_days_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_fulfillment_window(&env.registry, &auth, 90 * MS_PER_DAY + 1);
    abort
}

#[test]
fun new_fulfillment_window_applies_only_to_requests_made_after_it() {
    let (mut env, mut vault, mut shares) = setup_queue(config());
    let part = shares.split(400_000, env.scenario.ctx());
    let first = env.request(&mut vault, part, 1);
    let auth = env.owner_auth(&vault);
    vault.set_fulfillment_window(&env.registry, &auth, 0);
    env.scenario.next_tx(ALICE);
    let second = env.request(&mut vault, shares, 2);

    assert_eq!(first.expires_at_ms(), option::some(START_MS + 8 * MS_PER_DAY));
    // A window of zero means the new request never expires.
    assert_eq!(second.eligible_at_ms(), START_MS + MS_PER_DAY);
    assert_eq!(second.expires_at_ms(), option::none());
    destroy(first);
    destroy(second);
    destroy(vault);
    env.teardown();
}

#[test]
fun request_made_after_the_cooldown_is_set_to_zero_finalizes_at_once() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let auth = env.owner_auth(&vault);
    vault.set_cooldown(&env.registry, &auth, 0);
    env.scenario.next_tx(ALICE);
    let request = env.request(&mut vault, shares, 1);
    assert_eq!(request.eligible_at_ms(), START_MS);
    env.finalize(&mut vault, request);
    assert_eq!(vault.total_supply(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun queue_timing_can_be_set_while_paused_and_with_no_queue_attached() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    assert!(!vault.queue_attached());
    let auth = env.owner_auth(&vault);
    vault.set_cooldown(&env.registry, &auth, 3 * MS_PER_DAY);
    vault.set_fulfillment_window(&env.registry, &auth, 14 * MS_PER_DAY);
    assert_eq!(vault.cooldown_ms(), 3 * MS_PER_DAY);
    assert_eq!(vault.fulfillment_window_ms(), 14 * MS_PER_DAY);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun setting_the_cooldown_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.set_cooldown(&env.registry, &auth, 3 * MS_PER_DAY);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun setting_the_fulfillment_window_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.set_fulfillment_window(&env.registry, &auth, 14 * MS_PER_DAY);
    abort
}

// === Metadata ===

#[test]
fun owner_updates_the_share_metadata_with_one_event() {
    let (mut env, vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_metadata(
        &env.registry,
        &mut env.share_currency,
        &auth,
        b"Vault Share".to_string(),
        b"Receipt for deposits".to_string(),
        b"https://example.com/share.png".to_string(),
    );

    assert_eq!(env.share_currency.name(), b"Vault Share".to_string());
    assert_eq!(env.share_currency.description(), b"Receipt for deposits".to_string());
    assert_eq!(env.share_currency.icon_url(), b"https://example.com/share.png".to_string());
    // The symbol and the decimals cannot be changed.
    assert_eq!(env.share_currency.symbol(), b"SHR".to_string());
    assert_eq!(env.share_currency.decimals(), DECIMALS);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(object::id(&vault), b"update_metadata".to_string()),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun each_metadata_value_alone_counts_as_a_change() {
    let (mut env, vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    let empty = b"".to_string();
    vault.update_metadata(
        &env.registry,
        &mut env.share_currency,
        &auth,
        b"Vault Share".to_string(),
        empty,
        empty,
    );
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);

    env.scenario.next_tx(OWNER);
    vault.update_metadata(
        &env.registry,
        &mut env.share_currency,
        &auth,
        b"Vault Share".to_string(),
        b"Receipt".to_string(),
        empty,
    );
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);

    env.scenario.next_tx(OWNER);
    vault.update_metadata(
        &env.registry,
        &mut env.share_currency,
        &auth,
        b"Vault Share".to_string(),
        b"Receipt".to_string(),
        b"https://example.com/share.png".to_string(),
    );
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);
    assert_eq!(env.share_currency.name(), b"Vault Share".to_string());
    assert_eq!(env.share_currency.description(), b"Receipt".to_string());
    assert_eq!(env.share_currency.icon_url(), b"https://example.com/share.png".to_string());
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_metadata_emits_nothing() {
    let (mut env, vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_metadata(
        &env.registry,
        &mut env.share_currency,
        &auth,
        b"Test Share".to_string(),
        b"".to_string(),
        b"".to_string(),
    );
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun metadata_can_be_updated_while_paused() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    let auth = env.owner_auth(&vault);
    vault.update_metadata(
        &env.registry,
        &mut env.share_currency,
        &auth,
        b"Vault Share".to_string(),
        b"".to_string(),
        b"".to_string(),
    );
    assert_eq!(env.share_currency.name(), b"Vault Share".to_string());
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun updating_the_metadata_through_a_retired_version_is_rejected() {
    let (mut env, vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.update_metadata(
        &env.registry,
        &mut env.share_currency,
        &auth,
        b"Vault Share".to_string(),
        b"".to_string(),
        b"".to_string(),
    );
    abort
}

// === Subaccounts ===

#[test]
fun owner_registers_a_subaccount_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert!(vault.is_subaccount(SUBACCOUNT));
    assert!(!vault.is_subaccount(OTHER_SUBACCOUNT));
    assert_eq!(vault.subaccount_count(), 1);
    assert_eq!(
        event::events_by_type<SubaccountRegistered<TEST_ASSET, TEST_SHARE>>(),
        vector[events::subaccount_registered_for_testing(object::id(&vault), SUBACCOUNT)],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun registering_the_same_subaccount_again_changes_nothing_and_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);

    env.scenario.next_tx(OWNER);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert!(vault.is_subaccount(SUBACCOUNT));
    assert_eq!(vault.subaccount_count(), 1);
    assert_eq!(event::events_by_type<SubaccountRegistered<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun operator_address_can_be_registered_next_to_another_subaccount() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    vault.register_subaccount(&env.registry, &auth, OPERATOR);
    assert!(vault.is_subaccount(OPERATOR));
    assert_eq!(vault.subaccount_count(), 2);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EInvalidSubaccount, location = vault)]
fun zero_address_cannot_be_a_subaccount() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, @0x0);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidSubaccount, location = vault)]
fun vault_address_cannot_be_a_subaccount() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    let vault_address = object::id_address(&vault);
    vault.register_subaccount(&env.registry, &auth, vault_address);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidSubaccount, location = vault)]
fun registry_address_cannot_be_a_subaccount() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    let registry_address = object::id_address(&env.registry);
    vault.register_subaccount(&env.registry, &auth, registry_address);
    abort
}

#[test]
fun owner_deregisters_a_subaccount_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    vault.register_subaccount(&env.registry, &auth, OTHER_SUBACCOUNT);

    env.scenario.next_tx(OWNER);
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert!(!vault.is_subaccount(SUBACCOUNT));
    assert!(vault.is_subaccount(OTHER_SUBACCOUNT));
    assert_eq!(vault.subaccount_count(), 1);
    assert_eq!(
        event::events_by_type<SubaccountDeregistered<TEST_ASSET, TEST_SHARE>>(),
        vector[events::subaccount_deregistered_for_testing(object::id(&vault), SUBACCOUNT)],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun deregistering_an_unregistered_address_changes_nothing_and_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    vault.deregister_subaccount(&env.registry, &auth, OTHER_SUBACCOUNT);
    assert!(vault.is_subaccount(SUBACCOUNT));
    assert_eq!(vault.subaccount_count(), 1);
    assert_eq!(event::events_by_type<SubaccountDeregistered<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun subaccounts_can_be_registered_and_deregistered_while_paused() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert_eq!(vault.subaccount_count(), 1);
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert_eq!(vault.subaccount_count(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun registration_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun deregistration_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    env.retire_current_version();
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);
    abort
}

#[test]
fun deregistered_subaccount_can_be_registered_again() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);

    env.scenario.next_tx(OWNER);
    vault.register_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert!(vault.is_subaccount(SUBACCOUNT));
    assert_eq!(vault.subaccount_count(), 1);
    assert_eq!(event::events_by_type<SubaccountRegistered<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    env.teardown();
}

#[test]
fun subaccount_can_be_deregistered_while_capital_is_deployed() {
    let (mut env, mut vault) = setup_deployed(600_000);
    let auth = env.owner_auth(&vault);
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert!(!vault.is_subaccount(SUBACCOUNT));
    assert_eq!(vault.subaccount_count(), 0);
    // The capital already sent stays in deployed AUM.
    assert_eq!(vault.deployed_aum(), 600_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    destroy(vault);
    env.teardown();
}

// === Deployment ===

#[test]
fun deployment_moves_idle_capital_into_deployed_aum() {
    let (mut env, mut vault) = setup_vault(config());
    let shares = env.deposit(&mut vault, 1_000_000);
    env.owner_registers(&mut vault, SUBACCOUNT);
    let auth = env.operator_auth(&vault);
    vault.operator_withdraw(&env.registry, &env.deny_list, &auth, SUBACCOUNT, 600_000);

    assert_eq!(vault.idle_assets(), 400_000);
    assert_eq!(vault.deployed_aum(), 600_000);
    // Moving capital leaves total assets and the price alone.
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    assert_eq!(vault.share_price(&env.registry), PAR);
    assert_eq!(
        event::events_by_type<OperatorWithdrew<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::operator_withdrew_for_testing(
                object::id(&vault),
                SUBACCOUNT,
                600_000,
                600_000,
                1_000_000,
                1_000_000,
            ),
        ],
    );
    // The capital reaches the subaccount, not the Operator.
    env.scenario.next_tx(ALICE);
    assert_eq!(ts::settled_balance<TEST_ASSET>(SUBACCOUNT), 600_000);
    assert_eq!(ts::settled_balance<TEST_ASSET>(OPERATOR), 0);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun deployments_to_several_subaccounts_add_up_in_deployed_aum() {
    let (mut env, mut vault) = setup_deployed(100_000);
    env.owner_registers(&mut vault, OTHER_SUBACCOUNT);
    env.operator_deploys(&mut vault, OTHER_SUBACCOUNT, 200_000);
    let auth = env.operator_auth(&vault);
    vault.operator_withdraw(&env.registry, &env.deny_list, &auth, SUBACCOUNT, 50_000);

    assert_eq!(vault.deployed_aum(), 350_000);
    assert_eq!(vault.idle_assets(), 650_000);
    // The event names the subaccount that was paid.
    assert_eq!(
        event::events_by_type<OperatorWithdrew<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::operator_withdrew_for_testing(
                object::id(&vault),
                SUBACCOUNT,
                50_000,
                350_000,
                1_000_000,
                1_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun deployment_of_all_idle_capital_succeeds() {
    let (mut env, mut vault) = setup_deployed(1_000_000);
    assert_eq!(vault.idle_assets(), 0);
    assert_eq!(vault.deployed_aum(), 1_000_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EInsufficientLiquidity, location = vault)]
fun deployment_one_unit_beyond_idle_capital_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_deploys(&mut vault, SUBACCOUNT, 400_001);
    abort
}

#[test, expected_failure(abort_code = vault::ESubaccountNotRegistered, location = vault)]
fun deployment_with_no_registered_subaccount_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _shares = env.deposit(&mut vault, 1_000_000);
    env.operator_deploys(&mut vault, SUBACCOUNT, 1);
    abort
}

#[test, expected_failure(abort_code = vault::ESubaccountNotRegistered, location = vault)]
fun deployment_to_an_unregistered_address_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_deploys(&mut vault, OTHER_SUBACCOUNT, 1);
    abort
}

#[test, expected_failure(abort_code = vault::ESubaccountNotRegistered, location = vault)]
fun deployment_to_a_deregistered_subaccount_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let _shares = env.deposit(&mut vault, 1_000_000);
    env.owner_registers(&mut vault, SUBACCOUNT);
    let auth = env.owner_auth(&vault);
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 1);
    abort
}

#[test, expected_failure(abort_code = vault::EZeroAmount, location = vault)]
fun deployment_of_nothing_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_deploys(&mut vault, SUBACCOUNT, 0);
    abort
}

#[test]
fun deployment_works_while_paused() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.owner_pauses(&mut vault);
    env.operator_deploys(&mut vault, SUBACCOUNT, 100_000);
    assert_eq!(vault.deployed_aum(), 700_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun deployment_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    let auth = env.operator_auth(&vault);
    env.retire_current_version();
    vault.operator_withdraw(&env.registry, &env.deny_list, &auth, SUBACCOUNT, 1);
    abort
}

// === Capital return ===

#[test]
fun return_moves_deployed_aum_back_to_idle() {
    let (mut env, mut vault) = setup_deployed(600_000);
    let auth = env.operator_auth(&vault);
    let payment = coin::mint_for_testing<TEST_ASSET>(250_000, env.scenario.ctx());
    vault.operator_deposit(&env.registry, payment, &auth);

    assert_eq!(vault.idle_assets(), 650_000);
    assert_eq!(vault.deployed_aum(), 350_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    assert_eq!(vault.share_price(&env.registry), PAR);
    assert_eq!(
        event::events_by_type<OperatorDeposited<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::operator_deposited_for_testing(
                object::id(&vault),
                250_000,
                350_000,
                1_000_000,
                1_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun return_of_all_deployed_aum_succeeds() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_returns(&mut vault, 600_000);
    assert_eq!(vault.deployed_aum(), 0);
    assert_eq!(vault.idle_assets(), 1_000_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EReturnExceedsDeployedAum, location = vault)]
fun return_one_unit_above_deployed_aum_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_returns(&mut vault, 600_001);
    abort
}

#[test]
fun return_succeeds_with_no_subaccount_registered() {
    let (mut env, mut vault) = setup_deployed(600_000);
    let auth = env.owner_auth(&vault);
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert_eq!(vault.subaccount_count(), 0);
    env.operator_returns(&mut vault, 600_000);
    assert_eq!(vault.deployed_aum(), 0);
    assert_eq!(vault.idle_assets(), 1_000_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EZeroAmount, location = vault)]
fun return_of_nothing_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_returns(&mut vault, 0);
    abort
}

#[test]
fun return_works_while_paused() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.owner_pauses(&mut vault);
    env.operator_returns(&mut vault, 100_000);
    assert_eq!(vault.deployed_aum(), 500_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun return_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    let auth = env.operator_auth(&vault);
    let payment = coin::mint_for_testing<TEST_ASSET>(1, env.scenario.ctx());
    env.retire_current_version();
    vault.operator_deposit(&env.registry, payment, &auth);
    abort
}

#[test]
fun return_of_a_reported_gain_succeeds_in_full() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_reports(&mut vault, 660_000);
    let auth = env.operator_auth(&vault);
    let payment = coin::mint_for_testing<TEST_ASSET>(660_000, env.scenario.ctx());
    vault.operator_deposit(&env.registry, payment, &auth);

    assert_eq!(vault.idle_assets(), 1_060_000);
    assert_eq!(vault.deployed_aum(), 0);
    assert_eq!(
        event::events_by_type<OperatorDeposited<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::operator_deposited_for_testing(
                object::id(&vault),
                660_000,
                0,
                1_060_000,
                1_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

// === AUM report ===

#[test]
fun report_of_a_gain_raises_deployed_aum_and_the_price() {
    let (mut env, mut vault) = setup_deployed(500_000);
    let auth = env.operator_auth(&vault);
    // Exactly the +10% bound of the 500,000 deployed.
    vault.operator_update_aum(&env.registry, &auth, 550_000, &env.clock);

    assert_eq!(vault.deployed_aum(), 550_000);
    assert_eq!(vault.idle_assets(), 500_000);
    assert_eq!(vault.total_assets(&env.registry), 1_050_000);
    assert_eq!(vault.share_price(&env.registry), 1_050_000);
    assert_eq!(
        event::events_by_type<AumUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::aum_updated_for_testing(
                object::id(&vault),
                500_000,
                550_000,
                1_050_000,
                1_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun report_of_a_loss_lowers_deployed_aum_and_the_price() {
    let (mut env, mut vault) = setup_deployed(500_000);
    // Exactly the -5% bound of the 500,000 deployed.
    env.operator_reports(&mut vault, 475_000);
    assert_eq!(vault.deployed_aum(), 475_000);
    assert_eq!(vault.total_assets(&env.registry), 975_000);
    assert_eq!(vault.share_price(&env.registry), 975_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = aum_limits::EChangeAboveLimit, location = aum_limits)]
fun report_one_unit_above_the_increase_bound_is_rejected() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_001);
    abort
}

#[test, expected_failure(abort_code = aum_limits::EChangeAboveLimit, location = aum_limits)]
fun report_one_unit_below_the_decrease_bound_is_rejected() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 474_999);
    abort
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun reports_within_24_hours_share_one_cumulative_budget() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_000);
    env.advance_to(MS_PER_DAY - 1);
    env.operator_reports(&mut vault, 550_001);
    abort
}

#[test]
fun report_24_hours_later_gets_a_new_cumulative_budget() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_000);
    env.advance_to(MS_PER_DAY);
    env.operator_reports(&mut vault, 605_000);
    assert_eq!(vault.deployed_aum(), 605_000);
    assert_eq!(vault.aum_limits().window_start_ms(), START_MS + MS_PER_DAY);
    assert_eq!(vault.aum_limits().window_base(), 550_000);
    assert_eq!(vault.aum_limits().window_increase(), 55_000);
    destroy(vault);
    env.teardown();
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun deployment_moves_the_base_of_the_window_without_reopening_it() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_000);
    // Deployed AUM is now 950,000. The window measures from 900,000 and has counted 50,000.
    env.operator_deploys(&mut vault, SUBACCOUNT, 400_000);
    env.operator_reports(&mut vault, 990_001);
    abort
}

#[test]
fun report_up_to_the_bound_of_the_moved_base_is_accepted() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_000);
    env.operator_deploys(&mut vault, SUBACCOUNT, 400_000);
    assert_eq!(vault.aum_limits().window_base(), 900_000);
    env.operator_reports(&mut vault, 990_000);
    assert_eq!(vault.aum_limits().window_increase(), 90_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = aum_limits::EReportFromZero, location = aum_limits)]
fun report_from_no_deployed_aum_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    // Nothing is deployed, so there is no value for a report to move.
    env.operator_reports(&mut vault, 1);
    abort
}

#[test]
fun report_of_zero_from_no_deployed_aum_changes_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    env.operator_reports(&mut vault, 0);
    assert_eq!(vault.deployed_aum(), 0);
    assert!(!vault.aum_limits().window_open());
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = aum_limits::EReportFromZero, location = aum_limits)]
fun report_after_every_deployed_unit_was_returned_is_rejected() {
    let (mut env, mut vault) = setup_deployed(600_000);
    // Returning the whole deployment brings the baseline back to zero.
    env.operator_returns(&mut vault, 600_000);
    assert_eq!(vault.deployed_aum(), 0);
    env.operator_reports(&mut vault, 1_000_000_000);
    abort
}

#[test]
fun first_report_after_a_deployment_is_bounded_by_the_deployment() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_reports(&mut vault, 660_000);
    assert_eq!(vault.deployed_aum(), 660_000);
    destroy(vault);
    env.teardown();
}

#[test]
fun small_first_deployment_does_not_cap_reports_after_a_large_one() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    // A trial deployment of 100 and its first report open the window at 100.
    env.operator_deploys(&mut vault, SUBACCOUNT, 100);
    env.operator_reports(&mut vault, 105);
    assert_eq!(vault.aum_limits().window_base(), 100);
    env.operator_deploys(&mut vault, SUBACCOUNT, 900_000_000);
    // The base follows the capital, so an ordinary gain on it is within the window's bound.
    assert_eq!(vault.aum_limits().window_base(), 900_000_100);
    env.operator_reports(&mut vault, 900_090_105);
    assert_eq!(vault.deployed_aum(), 900_090_105);
    assert_eq!(vault.aum_limits().window_increase(), 90_005);
    destroy(vault);
    env.teardown();
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun returned_capital_lowers_what_the_window_still_allows() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.operator_reports(&mut vault, 630_000);
    env.operator_returns(&mut vault, 500_000);
    assert_eq!(vault.aum_limits().window_base(), 100_000);
    // 30,000 is already counted against a base of 100,000, above its 10%.
    env.operator_reports(&mut vault, 130_001);
    abort
}

#[
    test,
    expected_failure(
        abort_code = aum_limits::ECumulativeChangeAboveLimit,
        location = aum_limits,
    ),
]
fun returning_and_deploying_again_does_not_reset_the_window() {
    let (mut env, mut vault) = setup_deployed(600_000);
    // The whole increase budget of the window is used.
    env.operator_reports(&mut vault, 660_000);
    env.operator_returns(&mut vault, 660_000);
    assert_eq!(vault.deployed_aum(), 0);
    assert!(vault.aum_limits().window_open());
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.operator_reports(&mut vault, 600_001);
    abort
}

#[test]
fun unchanged_report_still_emits_an_event() {
    let (mut env, mut vault) = setup_deployed(500_000);
    let auth = env.operator_auth(&vault);
    vault.operator_update_aum(&env.registry, &auth, 500_000, &env.clock);
    assert_eq!(vault.deployed_aum(), 500_000);
    assert_eq!(
        event::events_by_type<AumUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::aum_updated_for_testing(
                object::id(&vault),
                500_000,
                500_000,
                1_000_000,
                1_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EAumIncreaseWhilePaused, location = vault)]
fun report_of_a_gain_is_rejected_while_paused() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.owner_pauses(&mut vault);
    env.operator_reports(&mut vault, 500_001);
    abort
}

#[test]
fun report_of_a_loss_or_no_change_works_while_paused() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.owner_pauses(&mut vault);
    env.operator_reports(&mut vault, 500_000);
    env.operator_reports(&mut vault, 499_999);
    assert_eq!(vault.deployed_aum(), 499_999);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun report_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_deployed(500_000);
    let auth = env.operator_auth(&vault);
    env.retire_current_version();
    vault.operator_update_aum(&env.registry, &auth, 500_000, &env.clock);
    abort
}

#[test]
fun subaccount_can_be_deregistered_after_a_reported_loss() {
    let (mut env, mut vault) = setup_deployed(600_000);
    let auth = env.owner_auth(&vault);
    vault.set_aum_limits(&env.registry, &auth, 10_000, 10_000);
    vault.set_aum_cumulative_limits(&env.registry, &auth, 10_000, 10_000);
    env.operator_reports(&mut vault, 0);
    assert_eq!(vault.deployed_aum(), 0);
    let auth = env.owner_auth(&vault);
    vault.deregister_subaccount(&env.registry, &auth, SUBACCOUNT);
    assert!(!vault.is_subaccount(SUBACCOUNT));
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(arithmetic_error, location = vault)]
fun deployment_that_would_overflow_deployed_aum_aborts() {
    let (mut env, mut vault) = setup_vault(config());
    let _shares = env.deposit(&mut vault, 1_000_000);
    // Reports bring deployed AUM to the largest value, with one unit left idle.
    env.set_ledger(&mut vault, 1, (1 << 63) - 1);
    let owner = env.owner_auth(&vault);
    vault.set_aum_cumulative_limits(&env.registry, &owner, 10_000, 10_000);
    env.operator_reports(&mut vault, u64::max_value!() - 1);
    let owner = env.owner_auth(&vault);
    vault.set_aum_cumulative_limits(&env.registry, &owner, 10_000, 10_000);
    env.operator_reports(&mut vault, u64::max_value!());
    env.operator_deploys(&mut vault, SUBACCOUNT, 1);
    abort
}

// === AUM limit settings ===

#[test]
fun owner_sets_report_limits_with_one_event_and_keeps_the_window() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_000);
    let auth = env.owner_auth(&vault);
    vault.set_aum_limits(&env.registry, &auth, 2_000, 1_500);

    assert_eq!(vault.aum_limits().increase_bps(), 2_000);
    assert_eq!(vault.aum_limits().decrease_bps(), 1_500);
    assert_eq!(vault.aum_limits().cumulative_increase_bps(), 1_000);
    assert_eq!(vault.aum_limits().cumulative_decrease_bps(), 500);
    assert_eq!(vault.aum_limits().window_base(), 500_000);
    assert_eq!(vault.aum_limits().window_increase(), 50_000);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(
                object::id(&vault),
                b"set_aum_limits".to_string(),
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_unchanged_report_limits_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_aum_limits(&env.registry, &auth, 1_000, 500);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_sets_cumulative_limits_with_one_event_and_closes_the_window() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_000);
    let auth = env.owner_auth(&vault);
    vault.set_aum_cumulative_limits(&env.registry, &auth, 3_000, 2_500);

    assert_eq!(vault.aum_limits().cumulative_increase_bps(), 3_000);
    assert_eq!(vault.aum_limits().cumulative_decrease_bps(), 2_500);
    assert_eq!(vault.aum_limits().increase_bps(), 1_000);
    assert_eq!(vault.aum_limits().decrease_bps(), 500);
    assert_eq!(vault.aum_limits().window_base(), 0);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(
                object::id(&vault),
                b"set_aum_cumulative_limits".to_string(),
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_cumulative_limits_reopens_an_exhausted_window() {
    let (mut env, mut vault) = setup_deployed(500_000);
    env.operator_reports(&mut vault, 550_000);
    let auth = env.owner_auth(&vault);
    vault.set_aum_cumulative_limits(&env.registry, &auth, 1_000, 500);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);

    // Within the same 24 hours the next report starts a window from 550,000.
    env.operator_reports(&mut vault, 605_000);
    assert_eq!(vault.deployed_aum(), 605_000);
    assert_eq!(vault.aum_limits().window_base(), 550_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun report_limit_above_full_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_aum_limits(&env.registry, &auth, 10_001, 500);
    abort
}

#[test, expected_failure(abort_code = aum_limits::ELimitAboveFull, location = aum_limits)]
fun cumulative_limit_above_full_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.set_aum_cumulative_limits(&env.registry, &auth, 1_000, 10_001);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun setting_report_limits_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.set_aum_limits(&env.registry, &auth, 2_000, 1_500);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun setting_cumulative_limits_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.set_aum_cumulative_limits(&env.registry, &auth, 2_000, 1_500);
    abort
}

// === Management fee ===

#[test]
fun management_fee_accrues_on_idle_and_deployed_capital_into_the_pool() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.advance_to(HALF_YEAR_MS);
    // BOB holds no role.
    env.scenario.next_tx(BOB);
    vault.charge_management_fee(&env.registry, &env.clock);

    // 2% a year on 1,000,000 for half a year.
    assert_eq!(vault.total_collectable_fees(), 10_000);
    assert_eq!(vault.idle_assets(), 400_000);
    assert_eq!(vault.deployed_aum(), 600_000);
    assert_eq!(vault.total_assets(&env.registry), 990_000);
    assert_eq!(vault.share_price(&env.registry), 990_000);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS + HALF_YEAR_MS);
    assert_eq!(
        event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::management_fee_charged_for_testing(
                object::id(&vault),
                10_000,
                START_MS + HALF_YEAR_MS,
                990_000,
                1_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_rounds_down() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.advance_to(MS_PER_DAY);
    vault.charge_management_fee(&env.registry, &env.clock);
    // 2% a year on 1,000,000 for one day is 54.79.
    assert_eq!(vault.total_collectable_fees(), 54);
    destroy(vault);
    env.teardown();
}

#[test]
fun later_management_fee_covers_only_the_time_since_the_last_charge_on_net_assets() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.advance_to(HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 10_000);

    // The second half-year is charged on 990,000: the pool is no longer part of NAV.
    env.advance_to(2 * HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 19_900);
    assert_eq!(vault.total_assets(&env.registry), 980_100);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_charged_twice_at_the_same_time_charges_once() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.advance_to(HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 10_000);
    // The second call changes nothing, so it emits nothing.
    assert_eq!(event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_is_charged_on_a_gain_reported_before_it() {
    let (mut env, mut vault) = setup_deployed(600_000);
    env.advance_to(HALF_YEAR_MS);
    env.operator_reports(&mut vault, 660_000);
    vault.charge_management_fee(&env.registry, &env.clock);
    // 2% a year on 1,060,000 for half a year.
    assert_eq!(vault.total_collectable_fees(), 10_600);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_adds_to_instant_fees_already_in_the_pool() {
    let mut config = config();
    config.instant_redemption_fee_bps = 100;
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    let part = shares.split(500_000, env.scenario.ctx());
    destroy(env.redeem(&mut vault, part));
    assert_eq!(vault.total_collectable_fees(), 5_000);

    env.advance_to(HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);
    // 2% a year on the 500,000 left for half a year, on top of the instant fee.
    assert_eq!(vault.total_collectable_fees(), 10_000);
    assert_eq!(vault.total_assets(&env.registry), 495_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun zero_management_rate_charges_nothing_and_still_advances_the_timestamp() {
    let mut config = config();
    config.management_fee_bps = 0;
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    env.advance_to(HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);

    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS + HALF_YEAR_MS);
    // Nothing was charged, so nothing is emitted.
    assert_eq!(event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_on_an_empty_vault_is_zero_and_advances_the_timestamp() {
    let (mut env, mut vault) = setup_vault(config());
    env.advance_to(HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS + HALF_YEAR_MS);

    // A deposit made now owes nothing for the time before the charge.
    destroy(env.deposit(&mut vault, 1_000_000));
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_with_no_time_elapsed_is_zero_and_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.scenario.next_tx(BOB);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS);
    assert_eq!(event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_below_one_unit_is_carried_and_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000_000));
    // 2% a year on 1,000,000,000 is 0.63 of a unit per second.
    env.advance_to(1_000);
    env.scenario.next_tx(BOB);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS + 1_000);
    assert_eq!(event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>().length(), 0);

    // A second later the two seconds owe 1.27 units: one is charged, and 0.27 stays carried.
    env.advance_to(2_000);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 1);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS + 2_000);
    assert_eq!(
        event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::management_fee_charged_for_testing(
                object::id(&vault),
                1,
                START_MS + 2_000,
                999_999_999,
                1_000_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun charging_every_second_collects_what_one_charge_would() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000_000));
    env.scenario.next_tx(BOB);
    1_000u64.do!(|second| {
        env.advance_to((second + 1) * 1_000);
        vault.charge_management_fee(&env.registry, &env.clock);
    });
    let every_second = vault.total_collectable_fees();
    // One charge after the same 1,000 seconds at the vault's 2% rate.
    let params = fees::new_params(200, 0, 0, 30 * MS_PER_DAY, vector[], vector[]);
    let mut once = fees::new_state(params, PAR, START_MS);
    assert_eq!(every_second, once.accrue_management_fee(1_000_000_000, START_MS + 1_000_000));
    assert_eq!(every_second, 634);
    destroy(once);
    destroy(vault);
    env.teardown();
}

#[test]
fun charge_before_a_deposit_keeps_earlier_time_off_the_depositor() {
    let (mut env, mut vault) = setup_vault(config());
    let alice = env.deposit(&mut vault, 1_000);
    env.advance_to(18 * MS_PER_DAY);
    env.scenario.next_tx(BOB);
    // 18 days at 2% on 1,000 units owe 0.99 of a unit, so this charge takes nothing.
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 0);
    let bob = env.deposit(&mut vault, 1_000_000_000_000);
    // No time has passed since BOB's charge: the 18 days must not be charged on his deposit.
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 0);
    let (bob_value, _) = vault.preview_redemption(&env.registry, bob.value(), false);
    assert_eq!(bob_value, 1_000_000_000_000);
    destroy(alice);
    destroy(bob);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_left_uncharged_takes_at_most_the_net_assets() {
    let mut config = config();
    config.management_fee_bps = 10_000;
    config.fee_collectors = two_collectors();
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    // 100% a year for two years would be twice what the vault holds.
    env.advance_to(4 * HALF_YEAR_MS);
    env.scenario.next_tx(BOB);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 1_000_000);
    assert_eq!(vault.idle_assets(), 1_000_000);
    assert_eq!(vault.total_assets(&env.registry), 0);
    assert_eq!(
        event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::management_fee_charged_for_testing(
                object::id(&vault),
                1_000_000,
                START_MS + 4 * HALF_YEAR_MS,
                0,
                1_000_000,
            ),
        ],
    );

    // The assets cover the pool, so the collectors can still be paid.
    vault.collect_fees(&env.registry);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.idle_assets(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun fee_charged_while_a_request_waits_stays_behind_when_it_is_finalized() {
    let (mut env, mut vault, shares) = setup_queue(config());
    let request = env.request(&mut vault, shares, 1);
    env.advance_to(MS_PER_DAY);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 54);

    // The last 1,000,000 shares are paid 999,946, the price after the fee.
    env.finalize(&mut vault, request);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.idle_assets(), 54);
    assert_eq!(vault.total_assets(&env.registry), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_is_charged_while_paused() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_pauses(&mut vault);
    env.advance_to(HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 10_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun charging_the_management_fee_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.retire_current_version();
    vault.charge_management_fee(&env.registry, &env.clock);
    abort
}

// === Fee collection ===

/// A vault whose pool holds a 5,000 instant fee: ALICE deposited 1,000,000 and redeemed
/// half at 1%. Idle is 505,000 and total assets are 500,000. ALICE is the next sender.
fun setup_pool(collectors: vector<Collector>): (Env, Vault<TEST_ASSET, TEST_SHARE>) {
    let mut config = config();
    config.instant_redemption_fee_bps = 100;
    config.fee_collectors = collectors;
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    let part = shares.split(500_000, env.scenario.ctx());
    destroy(env.redeem(&mut vault, part));
    destroy(shares);
    env.scenario.next_tx(ALICE);
    (env, vault)
}

#[test]
fun collection_splits_the_pool_and_leaves_the_dust_without_moving_nav() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    assert_eq!(vault.total_collectable_fees(), 5_000);
    // BOB holds no role.
    env.scenario.next_tx(BOB);
    vault.collect_fees(&env.registry);

    // 5,000 splits into 1,666 and 3,333; the last unit stays in the pool.
    assert_eq!(vault.total_collectable_fees(), 1);
    assert_eq!(vault.idle_assets(), 500_001);
    assert_eq!(vault.total_assets(&env.registry), 500_000);
    assert_eq!(vault.share_price(&env.registry), PAR);
    assert_eq!(
        event::events_by_type<FeesCollected<TEST_ASSET, TEST_SHARE>>(),
        vector[events::fees_collected_for_testing(object::id(&vault), 4_999, 1, 500_000, 500_000)],
    );
    // Each collector is paid its own share; the caller gets nothing.
    env.scenario.next_tx(BOB);
    assert_eq!(ts::settled_balance<TEST_ASSET>(COLLECTOR), 1_666);
    assert_eq!(ts::settled_balance<TEST_ASSET>(OTHER_COLLECTOR), 3_333);
    assert_eq!(ts::settled_balance<TEST_ASSET>(BOB), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun collection_skips_a_collector_whose_share_rounds_to_zero() {
    let collectors = vector[
        fees::collector(COLLECTOR, 1),
        fees::collector(OTHER_COLLECTOR, 999_999),
    ];
    let (env, mut vault) = setup_pool(collectors);
    vault.collect_fees(&env.registry);
    // One millionth of 5,000 is nothing; the other collector takes 4,999.
    assert_eq!(vault.total_collectable_fees(), 1);
    assert_eq!(vault.idle_assets(), 500_001);
    destroy(vault);
    env.teardown();
}

#[test]
fun collection_of_an_empty_pool_does_nothing() {
    let mut config = config();
    config.fee_collectors = two_collectors();
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    env.scenario.next_tx(BOB);
    vault.collect_fees(&env.registry);
    assert_eq!(vault.idle_assets(), 1_000_000);
    assert_eq!(event::events_by_type<FeesCollected<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun collection_of_a_pool_too_small_to_split_does_nothing() {
    let mut config = config();
    config.instant_redemption_fee_bps = 100;
    config.fee_collectors = two_collectors();
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    // 1% of 100 is a fee of 1, which neither collector's share reaches.
    let part = shares.split(100, env.scenario.ctx());
    destroy(env.redeem(&mut vault, part));
    assert_eq!(vault.total_collectable_fees(), 1);

    env.scenario.next_tx(BOB);
    vault.collect_fees(&env.registry);
    assert_eq!(vault.total_collectable_fees(), 1);
    assert_eq!(vault.idle_assets(), 999_901);
    assert_eq!(event::events_by_type<FeesCollected<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENoFeeCollectors, location = vault)]
fun collection_without_collectors_is_rejected() {
    let (env, mut vault) = setup_pool(vector[]);
    vault.collect_fees(&env.registry);
    abort
}

#[test, expected_failure(abort_code = vault::ENoFeeCollectors, location = vault)]
fun collection_without_collectors_is_rejected_even_with_an_empty_pool() {
    let (env, mut vault) = setup_vault(config());
    vault.collect_fees(&env.registry);
    abort
}

#[test]
fun collection_that_takes_all_idle_capital_succeeds() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    env.owner_registers(&mut vault, SUBACCOUNT);
    // Leave exactly the 4,999 the collectors are owed.
    env.operator_deploys(&mut vault, SUBACCOUNT, 500_001);
    vault.collect_fees(&env.registry);
    assert_eq!(vault.idle_assets(), 0);
    assert_eq!(vault.total_collectable_fees(), 1);
    assert_eq!(vault.total_assets(&env.registry), 500_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EInsufficientLiquidity, location = vault)]
fun collection_one_unit_above_idle_capital_is_rejected() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 500_002);
    vault.collect_fees(&env.registry);
    abort
}

#[test]
fun collection_succeeds_once_deployed_capital_returns() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    env.owner_registers(&mut vault, SUBACCOUNT);
    // The Operator may deploy the pool's share of idle capital too.
    env.operator_deploys(&mut vault, SUBACCOUNT, 505_000);
    assert_eq!(vault.idle_assets(), 0);
    env.operator_returns(&mut vault, 10_000);
    vault.collect_fees(&env.registry);
    assert_eq!(vault.idle_assets(), 5_001);
    assert_eq!(vault.total_collectable_fees(), 1);
    destroy(vault);
    env.teardown();
}

#[test]
fun fees_are_collected_while_paused() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    env.owner_pauses(&mut vault);
    vault.collect_fees(&env.registry);
    assert_eq!(vault.total_collectable_fees(), 1);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun collecting_fees_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    env.retire_current_version();
    vault.collect_fees(&env.registry);
    abort
}

// === Performance fee ===

/// A vault 30 days after creation, when the watermark window has just elapsed, with a
/// reported gain of 60,000: 400,000 idle, 660,000 deployed and 1,000,000 shares.
/// At 20% the fee is 12,000. ALICE is the next sender.
fun setup_gain(recipients: vector<Collector>): (Env, Vault<TEST_ASSET, TEST_SHARE>) {
    let mut config = config();
    config.performance_fee_recipients = recipients;
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.advance_to(30 * MS_PER_DAY);
    env.operator_reports(&mut vault, 660_000);
    (env, vault)
}

#[test]
fun performance_fee_pays_recipients_from_idle_and_moves_the_watermark() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    // BOB holds no role.
    env.scenario.next_tx(BOB);
    vault.charge_performance_fees(&env.registry, &env.clock);

    // 12,000 splits into 3,999 and 8,000; the last unit stays with the holders.
    assert_eq!(vault.idle_assets(), 388_001);
    assert_eq!(vault.deployed_aum(), 660_000);
    assert_eq!(vault.total_assets(&env.registry), 1_048_001);
    // The watermark is the price before the fee: 1,060,000 / 1,000,000.
    assert_eq!(vault.fee_state().high_watermark(), 1_060_000);
    assert_eq!(vault.fee_state().watermark_updated_ms(), START_MS + 30 * MS_PER_DAY);
    // Nothing goes to the collectable pool, and no management fee is accrued.
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS);
    assert_eq!(
        event::events_by_type<PerformanceFeeCharged<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::performance_fee_charged_for_testing(
                object::id(&vault),
                11_999,
                1_060_000,
                START_MS + 30 * MS_PER_DAY,
                1_048_001,
                1_000_000,
            ),
        ],
    );
    // Each recipient is paid its own share; the caller gets nothing.
    env.scenario.next_tx(BOB);
    assert_eq!(ts::settled_balance<TEST_ASSET>(COLLECTOR), 3_999);
    assert_eq!(ts::settled_balance<TEST_ASSET>(OTHER_COLLECTOR), 8_000);
    assert_eq!(ts::settled_balance<TEST_ASSET>(BOB), 0);
    destroy(vault);
    env.teardown();
}

// A deposit leaves the performance fee to `charge_performance_fees`, as on EVM: a depositor
// above the watermark shares the fee on gains made before entering.

/// ALICE holds 1,000,000,000 shares, all of the capital is deployed, and a gain of 10% was
/// reported on day 29 of the 30-day window. The performance fee is 20%, paid to COLLECTOR,
/// and there is no management fee. BOB is the next sender.
fun setup_uncharged_gain(): (Env, Vault<TEST_ASSET, TEST_SHARE>, Coin<TEST_SHARE>) {
    let mut config = config();
    config.management_fee_bps = 0;
    config.performance_fee_recipients = one_collector(COLLECTOR);
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000_000);
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 1_000_000_000);
    env.advance_to(29 * MS_PER_DAY);
    env.operator_reports(&mut vault, 1_100_000_000);
    env.scenario.next_tx(BOB);
    (env, vault, shares)
}

#[test]
fun deposit_above_the_watermark_leaves_the_fee_and_the_watermark_alone() {
    let (mut env, mut vault, alice) = setup_uncharged_gain();
    assert_eq!(vault.preview_deposit(&env.registry, 1_100_000_000), 1_000_000_000);
    let bob = env.deposit(&mut vault, 1_100_000_000);

    // Priced at 1.10 with nothing taken out first.
    assert_eq!(bob.value(), 1_000_000_000);
    assert_eq!(vault.idle_assets(), 1_100_000_000);
    assert_eq!(vault.fee_state().high_watermark(), PAR);
    assert_eq!(vault.fee_state().watermark_updated_ms(), START_MS);
    assert_eq!(event::events_by_type<PerformanceFeeCharged<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(alice);
    destroy(bob);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_above_the_watermark_needs_no_idle_capital() {
    let (mut env, mut vault, alice) = setup_uncharged_gain();
    // Nothing is idle, and the deposit is smaller than the uncharged fee of 20,000,000.
    let bob = env.deposit(&mut vault, 19_999_999);
    assert_eq!(bob.value(), 18_181_817);
    assert_eq!(vault.idle_assets(), 19_999_999);
    destroy(alice);
    destroy(bob);
    destroy(vault);
    env.teardown();
}

#[test]
fun depositor_above_the_watermark_shares_the_next_charge() {
    let (mut env, mut vault, alice) = setup_uncharged_gain();
    let bob = env.deposit(&mut vault, 1_100_000_000);
    // The window counts from creation; the deposit did not restart it.
    env.advance_to(30 * MS_PER_DAY);
    vault.charge_performance_fees(&env.registry, &env.clock);

    // 2,200,000,000 against a watermark value of 2,000,000,000: 20% of 200,000,000.
    assert_eq!(vault.fee_state().high_watermark(), 1_100_000);
    env.scenario.next_tx(BOB);
    assert_eq!(ts::settled_balance<TEST_ASSET>(COLLECTOR), 40_000_000);
    // BOB pays half of the fee, on gains made before he entered.
    let (alice_value, _) = vault.preview_redemption(&env.registry, alice.value(), false);
    let (bob_value, _) = vault.preview_redemption(&env.registry, bob.value(), false);
    assert_eq!(alice_value, 1_080_000_000);
    assert_eq!(bob_value, 1_080_000_000);
    destroy(alice);
    destroy(bob);
    destroy(vault);
    env.teardown();
}

#[test]
fun performance_fee_is_measured_after_the_management_fee_charged_before_it() {
    let (env, mut vault) = setup_gain(two_collectors());
    // 2% a year on 1,060,000 for 30 days is 1,742.
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 1_742);
    vault.charge_performance_fees(&env.registry, &env.clock);

    // The gain is 58,258 once the pool is netted out: a fee of 11,651, paid as 3,883 and 7,767.
    assert_eq!(vault.idle_assets(), 388_350);
    assert_eq!(vault.total_assets(&env.registry), 1_046_608);
    destroy(vault);
    env.teardown();
}

#[test]
fun performance_fee_after_the_next_window_charges_only_gains_above_the_new_watermark() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    vault.charge_performance_fees(&env.registry, &env.clock);
    assert_eq!(vault.total_assets(&env.registry), 1_048_001);

    env.advance_to(60 * MS_PER_DAY);
    env.operator_reports(&mut vault, 726_000);
    vault.charge_performance_fees(&env.registry, &env.clock);
    // Total assets of 1,114,001 are 54,001 above the watermark value of 1,060,000.
    // 20% of that is 10,800, paid as 3,599 and 7,200.
    assert_eq!(vault.idle_assets(), 377_202);
    assert_eq!(vault.total_assets(&env.registry), 1_103_202);
    assert_eq!(vault.fee_state().high_watermark(), 1_114_001);
    destroy(vault);
    env.teardown();
}

#[test]
fun performance_fee_that_takes_all_idle_capital_succeeds() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    // Leave exactly the 11,999 the recipients are owed.
    env.operator_deploys(&mut vault, SUBACCOUNT, 388_001);
    vault.charge_performance_fees(&env.registry, &env.clock);
    assert_eq!(vault.idle_assets(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EInsufficientLiquidity, location = vault)]
fun performance_fee_one_unit_above_idle_capital_is_rejected() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    env.operator_deploys(&mut vault, SUBACCOUNT, 388_002);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

#[test]
fun performance_fee_succeeds_once_deployed_capital_returns() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    env.operator_deploys(&mut vault, SUBACCOUNT, 400_000);
    assert_eq!(vault.idle_assets(), 0);
    env.operator_returns(&mut vault, 12_000);
    vault.charge_performance_fees(&env.registry, &env.clock);
    assert_eq!(vault.idle_assets(), 1);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::EWatermarkWindowNotElapsed, location = fees)]
fun performance_fee_one_millisecond_before_the_window_elapses_is_rejected() {
    let mut config = config();
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.advance_to(30 * MS_PER_DAY - 1);
    env.operator_reports(&mut vault, 660_000);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

#[test, expected_failure(abort_code = fees::EWatermarkWindowNotElapsed, location = fees)]
fun second_performance_fee_inside_the_same_window_is_rejected() {
    let (env, mut vault) = setup_gain(two_collectors());
    vault.charge_performance_fees(&env.registry, &env.clock);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

#[test, expected_failure(abort_code = fees::ENoGainAboveWatermark, location = fees)]
fun performance_fee_without_a_gain_is_rejected() {
    let mut config = config();
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    env.advance_to(30 * MS_PER_DAY);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

#[test, expected_failure(abort_code = fees::ENoSharesOutstanding, location = fees)]
fun performance_fee_with_no_shares_outstanding_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.advance_to(30 * MS_PER_DAY);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

#[test, expected_failure(abort_code = fees::ENoSharesOutstanding, location = fees)]
fun performance_fee_is_not_charged_on_assets_reported_with_no_shares_outstanding() {
    let mut config = config();
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
    config.instant_redemption_fee_bps = 100;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000);
    destroy(env.redeem(&mut vault, shares));
    // The 10,000 left idle is owed as fees. Deployed, it gains 60, which belongs to no holder.
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 10_000);
    env.advance_to(30 * MS_PER_DAY);
    env.operator_reports(&mut vault, 10_060);
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.total_assets(&env.registry), 60);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

#[test]
fun reopened_vault_starts_again_from_a_par_watermark() {
    let mut config = config();
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000);
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.advance_to(30 * MS_PER_DAY);
    env.operator_reports(&mut vault, 660_000);
    vault.charge_performance_fees(&env.registry, &env.clock);
    assert_eq!(vault.fee_state().high_watermark(), 1_060_000);
    env.operator_returns(&mut vault, 660_000);
    destroy(env.redeem(&mut vault, shares));
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.total_assets(&env.registry), 0);

    // A new holder enters at par, so gains are measured from par again.
    destroy(env.deposit(&mut vault, 1_000_000));
    assert_eq!(vault.share_price(&env.registry), PAR);
    assert_eq!(vault.fee_state().high_watermark(), PAR);
    assert_eq!(
        event::events_by_type<HighWatermarkReset<TEST_ASSET, TEST_SHARE>>(),
        vector[events::high_watermark_reset_for_testing(object::id(&vault), 1_060_000, PAR)],
    );
    // The time of the last crystallization is kept.
    assert_eq!(vault.fee_state().watermark_updated_ms(), START_MS + 30 * MS_PER_DAY);

    // A gain of 3%, below the earlier watermark of 1.06, is charged: 20% of 30,000 is 6,000,
    // paid as 1,999 and 4,000.
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.advance_to(60 * MS_PER_DAY);
    env.operator_reports(&mut vault, 630_000);
    vault.charge_performance_fees(&env.registry, &env.clock);
    assert_eq!(vault.idle_assets(), 394_001);
    assert_eq!(vault.fee_state().high_watermark(), 1_030_000);
    destroy(vault);
    env.teardown();
}

#[test]
fun sole_holder_cannot_carry_an_inflated_watermark_into_a_reopened_vault() {
    let mut config = config();
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    let mut shares = env.deposit(&mut vault, 1_000_000);
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.advance_to(30 * MS_PER_DAY);
    env.operator_reports(&mut vault, 660_000);
    env.operator_returns(&mut vault, 660_000);

    // The holder keeps one share. Rounding leaves 2 units behind it, so the price reads
    // twice par, and crystallizing there lifts the watermark for a fee of zero.
    let last = shares.split(1, env.scenario.ctx());
    destroy(env.redeem(&mut vault, shares));
    assert_eq!(vault.total_supply(), 1);
    assert_eq!(vault.total_assets(&env.registry), 2);
    vault.charge_performance_fees(&env.registry, &env.clock);
    assert_eq!(vault.fee_state().high_watermark(), 2 * PAR);

    // Leaving and entering again at par does not keep that watermark.
    destroy(env.redeem(&mut vault, last));
    assert_eq!(vault.total_supply(), 0);
    destroy(env.deposit(&mut vault, 1_000_000));
    assert_eq!(vault.fee_state().high_watermark(), PAR);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_into_a_vault_with_holders_keeps_the_watermark() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    vault.charge_performance_fees(&env.registry, &env.clock);
    env.scenario.next_tx(BOB);
    destroy(env.deposit(&mut vault, 500_000));
    assert_eq!(vault.fee_state().high_watermark(), 1_060_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::EFeeShareTooLow, location = fees)]
fun performance_fee_is_rejected_when_a_recipient_would_get_nothing() {
    // One millionth of the 12,000 fee rounds down to zero.
    let recipients = vector[
        fees::collector(COLLECTOR, 1),
        fees::collector(OTHER_COLLECTOR, 999_999),
    ];
    let (env, mut vault) = setup_gain(recipients);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

/// The vault of setup_gain with a performance rate of zero and two recipients.
/// ALICE is the next sender.
fun setup_gain_at_zero_rate(): (Env, Vault<TEST_ASSET, TEST_SHARE>) {
    let mut config = config();
    config.performance_fee_rate = 0;
    config.performance_fee_recipients = two_collectors();
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.advance_to(30 * MS_PER_DAY);
    env.operator_reports(&mut vault, 660_000);
    (env, vault)
}

#[test]
fun zero_performance_fee_pays_no_one_and_still_moves_the_watermark() {
    let (mut env, mut vault) = setup_gain_at_zero_rate();
    env.scenario.next_tx(BOB);
    vault.charge_performance_fees(&env.registry, &env.clock);

    assert_eq!(vault.idle_assets(), 400_000);
    assert_eq!(vault.total_assets(&env.registry), 1_060_000);
    assert_eq!(vault.fee_state().high_watermark(), 1_060_000);
    assert_eq!(vault.fee_state().watermark_updated_ms(), START_MS + 30 * MS_PER_DAY);
    assert_eq!(
        event::events_by_type<PerformanceFeeCharged<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::performance_fee_charged_for_testing(
                object::id(&vault),
                0,
                1_060_000,
                START_MS + 30 * MS_PER_DAY,
                1_060_000,
                1_000_000,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::ENoGainAboveWatermark, location = fees)]
fun gain_crystallized_at_a_zero_rate_is_not_charged_by_a_later_rate() {
    let (mut env, mut vault) = setup_gain_at_zero_rate();
    vault.charge_performance_fees(&env.registry, &env.clock);
    // The Owner takes the whole gain from now on; the 60,000 is already behind the watermark.
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 1_000_000);
    env.advance_to(60 * MS_PER_DAY);
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

#[test]
fun gain_too_small_for_a_fee_only_moves_the_watermark() {
    let mut config = config();
    config.performance_fee_recipients = two_collectors();
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    destroy(env.deposit(&mut vault, 1_000_000));
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 600_000);
    env.advance_to(30 * MS_PER_DAY);
    env.operator_reports(&mut vault, 600_004);
    vault.charge_performance_fees(&env.registry, &env.clock);
    // 20% of a gain of 4 is 0.8, which rounds down to no fee.
    assert_eq!(vault.idle_assets(), 400_000);
    assert_eq!(vault.fee_state().high_watermark(), 1_000_004);
    destroy(vault);
    env.teardown();
}

#[test]
fun performance_fee_is_charged_while_paused() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    env.owner_pauses(&mut vault);
    vault.charge_performance_fees(&env.registry, &env.clock);
    assert_eq!(vault.idle_assets(), 388_001);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun charging_the_performance_fee_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    env.retire_current_version();
    vault.charge_performance_fees(&env.registry, &env.clock);
    abort
}

// === Management-fee timelock ===

/// The Owner schedules `rate_bps` at the current test time; ALICE is the next sender.
fun owner_schedules_rate(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>, rate_bps: u64) {
    let auth = env.owner_auth(vault);
    vault.schedule_management_fee_change(&env.registry, &auth, rate_bps, &env.clock);
    env.scenario.next_tx(ALICE);
}

#[test]
fun no_management_fee_change_is_pending_at_creation() {
    let (env, vault) = setup_vault(config());
    assert_eq!(vault.pending_management_fee(), option::none());
    assert_eq!(vault.management_fee_ready_at_ms(), option::none());
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_schedules_a_management_fee_change_that_waits_for_the_delay() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.schedule_management_fee_change(&env.registry, &auth, 300, &env.clock);

    assert_eq!(vault.pending_management_fee(), option::some(300));
    assert_eq!(vault.management_fee_ready_at_ms(), option::some(START_MS + 2 * MS_PER_DAY));
    assert_eq!(vault.fee_state().management_fee_bps(), 200);
    assert_eq!(
        event::events_by_type<ChangeScheduled<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::change_scheduled_for_testing(
                object::id(&vault),
                b"management_fee".to_string(),
                300,
                START_MS + 2 * MS_PER_DAY,
                START_MS + 16 * MS_PER_DAY,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_change_to_the_full_rate_can_be_scheduled() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 10_000);
    assert_eq!(vault.pending_management_fee(), option::some(10_000));
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun management_fee_change_above_the_full_rate_is_rejected_when_scheduled() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 10_001);
    abort
}

#[test]
fun scheduling_the_current_management_rate_is_allowed() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 200);
    assert_eq!(vault.pending_management_fee(), option::some(200));
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_change_executes_exactly_at_its_ready_time() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(2 * MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);

    assert_eq!(vault.fee_state().management_fee_bps(), 300);
    assert_eq!(vault.pending_management_fee(), option::none());
    assert_eq!(vault.management_fee_ready_at_ms(), option::none());
    assert_eq!(
        event::events_by_type<ChangeExecuted<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::change_executed_for_testing(
                object::id(&vault),
                b"management_fee".to_string(),
                200,
                300,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun executing_a_management_fee_change_closes_the_period_at_the_old_rate() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000));
    let auth = env.owner_auth(&vault);
    vault.schedule_management_fee_change(&env.registry, &auth, 10_000, &env.clock);
    env.advance_to(2 * MS_PER_DAY);
    // Two days at 2% a year on 1,000 owe 0.11 of a unit: nothing is charged.
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS + 2 * MS_PER_DAY);

    // The new rate of 100% a year applies to the one day after the change: 2.74 units.
    env.advance_to(3 * MS_PER_DAY);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 2);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = timelock::ENotReady, location = timelock)]
fun management_fee_change_one_millisecond_early_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(2 * MS_PER_DAY - 1);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    abort
}

#[test]
fun management_fee_change_executes_one_millisecond_before_it_expires() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    // Ready after the 2-day delay, and executable for 14 days from then.
    assert_eq!(vault.management_fee_expires_at_ms(), option::some(START_MS + 16 * MS_PER_DAY));
    env.advance_to(16 * MS_PER_DAY - 1);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    assert_eq!(vault.fee_state().management_fee_bps(), 300);
    assert_eq!(vault.management_fee_expires_at_ms(), option::none());
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = timelock::EExpired, location = timelock)]
fun management_fee_change_left_for_14_days_after_its_ready_time_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(16 * MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    abort
}

#[test]
fun expired_management_fee_change_is_cancelled_or_scheduled_again() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(20 * MS_PER_DAY);
    // The expired change is still listed until the Owner removes or replaces it.
    assert_eq!(vault.pending_management_fee(), option::some(300));
    let auth = env.owner_auth(&vault);
    vault.schedule_management_fee_change(&env.registry, &auth, 350, &env.clock);
    assert_eq!(vault.management_fee_ready_at_ms(), option::some(START_MS + 22 * MS_PER_DAY));
    assert_eq!(vault.management_fee_expires_at_ms(), option::some(START_MS + 36 * MS_PER_DAY));
    vault.cancel_management_fee_change(&env.registry, &auth);
    assert_eq!(vault.pending_management_fee(), option::none());
    destroy(vault);
    env.teardown();
}

#[test]
fun executing_a_change_charges_the_old_rate_first_and_the_new_rate_afterwards() {
    let (mut env, mut vault) = setup_vault(config());
    destroy(env.deposit(&mut vault, 1_000_000));
    // Scheduled two days before the half-year, so that it is ready exactly then.
    env.advance_to(HALF_YEAR_MS - 2 * MS_PER_DAY);
    env.owner_schedules_rate(&mut vault, 400);
    env.advance_to(HALF_YEAR_MS);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);

    // The first half-year is charged at 2% before the rate becomes 4%.
    assert_eq!(vault.total_collectable_fees(), 10_000);
    assert_eq!(vault.fee_state().fees_timestamp_ms(), START_MS + HALF_YEAR_MS);
    assert_eq!(
        event::events_by_type<ManagementFeeCharged<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::management_fee_charged_for_testing(
                object::id(&vault),
                10_000,
                START_MS + HALF_YEAR_MS,
                990_000,
                1_000_000,
            ),
        ],
    );

    // The second half-year costs 4% a year on 990,000.
    env.advance_to(2 * HALF_YEAR_MS);
    vault.charge_management_fee(&env.registry, &env.clock);
    assert_eq!(vault.total_collectable_fees(), 29_800);
    destroy(vault);
    env.teardown();
}

#[test]
fun rescheduling_replaces_the_pending_rate_and_restarts_the_delay() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    vault.schedule_management_fee_change(&env.registry, &auth, 500, &env.clock);

    assert_eq!(vault.pending_management_fee(), option::some(500));
    assert_eq!(vault.management_fee_ready_at_ms(), option::some(START_MS + 3 * MS_PER_DAY));
    // Replacing is reported as a new schedule, not as a cancellation.
    assert_eq!(
        event::events_by_type<ChangeScheduled<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::change_scheduled_for_testing(
                object::id(&vault),
                b"management_fee".to_string(),
                500,
                START_MS + 3 * MS_PER_DAY,
                START_MS + 17 * MS_PER_DAY,
            ),
        ],
    );
    assert_eq!(event::events_by_type<ChangeCancelled<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = timelock::ENotReady, location = timelock)]
fun rescheduled_change_cannot_execute_at_the_first_ready_time() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(MS_PER_DAY);
    env.owner_schedules_rate(&mut vault, 500);
    env.advance_to(2 * MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    abort
}

#[test]
fun owner_cancels_a_scheduled_management_fee_change() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    let auth = env.owner_auth(&vault);
    vault.cancel_management_fee_change(&env.registry, &auth);

    assert_eq!(vault.pending_management_fee(), option::none());
    assert_eq!(vault.management_fee_ready_at_ms(), option::none());
    assert_eq!(vault.fee_state().management_fee_bps(), 200);
    assert_eq!(
        event::events_by_type<ChangeCancelled<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::change_cancelled_for_testing(
                object::id(&vault),
                b"management_fee".to_string(),
                300,
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun cancelled_management_fee_change_cannot_execute() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    let auth = env.owner_auth(&vault);
    vault.cancel_management_fee_change(&env.registry, &auth);
    env.advance_to(2 * MS_PER_DAY);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun executed_management_fee_change_cannot_execute_again() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(2 * MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun executing_without_a_scheduled_management_fee_change_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    abort
}

#[test, expected_failure(abort_code = timelock::ENotScheduled, location = timelock)]
fun cancelling_without_a_scheduled_management_fee_change_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.cancel_management_fee_change(&env.registry, &auth);
    abort
}

#[test]
fun zero_delay_lets_a_scheduled_change_execute_at_once() {
    let mut config = config();
    config.timelock_delay_ms = 0;
    let (mut env, mut vault) = setup_vault(config);
    let auth = env.owner_auth(&vault);
    vault.schedule_management_fee_change(&env.registry, &auth, 300, &env.clock);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    assert_eq!(vault.fee_state().management_fee_bps(), 300);
    destroy(vault);
    env.teardown();
}

#[test]
fun management_fee_change_is_scheduled_and_executed_while_paused() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_pauses(&mut vault);
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(2 * MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    assert_eq!(vault.fee_state().management_fee_bps(), 300);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun scheduling_a_management_fee_change_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.schedule_management_fee_change(&env.registry, &auth, 300, &env.clock);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun executing_a_management_fee_change_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    env.advance_to(2 * MS_PER_DAY);
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.execute_management_fee_change(&env.registry, &auth, &env.clock);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun cancelling_a_management_fee_change_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    env.owner_schedules_rate(&mut vault, 300);
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.cancel_management_fee_change(&env.registry, &auth);
    abort
}

// === Fee settings ===

fun one_collector(addr: address): vector<Collector> {
    vector[fees::collector(addr, 1_000_000)]
}

#[test]
fun owner_updates_the_performance_fee_rate_with_one_event() {
    let (mut env, mut vault) = setup_vault(performance_config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 300_000);

    assert_eq!(vault.fee_state().performance_fee_rate(), 300_000);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(
                object::id(&vault),
                b"update_performance_fee".to_string(),
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_performance_fee_rate_emits_nothing() {
    let (mut env, mut vault) = setup_vault(performance_config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 200_000);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun performance_fee_rate_of_the_whole_gain_is_accepted() {
    let (mut env, mut vault) = setup_vault(performance_config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 1_000_000);
    assert_eq!(vault.fee_state().performance_fee_rate(), 1_000_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::ENoPerformanceFeeRecipients, location = fees)]
fun performance_fee_rate_cannot_be_raised_from_zero_with_no_recipient() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 1);
    abort
}

#[test]
fun performance_fee_rate_is_raised_from_zero_once_a_recipient_is_set() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee_collectors(&env.registry, &auth, one_collector(COLLECTOR));
    vault.update_performance_fee(&env.registry, &auth, 200_000);
    assert_eq!(vault.fee_state().performance_fee_rate(), 200_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun performance_fee_rate_above_the_whole_gain_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 1_000_001);
    abort
}

#[test]
fun raised_performance_fee_rate_applies_to_gains_not_yet_crystallized() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 400_000);
    vault.charge_performance_fees(&env.registry, &env.clock);
    // 40% of the 60,000 gain is 24,000, paid as 7,999 and 16,000.
    assert_eq!(vault.idle_assets(), 376_001);
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_updates_the_instant_redemption_fee_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_instant_redemption_fee(&env.registry, &auth, 75);

    assert_eq!(vault.fee_state().instant_redemption_fee_bps(), 75);
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(
                object::id(&vault),
                b"update_instant_redemption_fee".to_string(),
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun setting_the_same_instant_redemption_fee_emits_nothing() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_instant_redemption_fee(&env.registry, &auth, 0);
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun instant_redemption_fee_of_the_whole_amount_is_accepted() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_instant_redemption_fee(&env.registry, &auth, 10_000);
    assert_eq!(vault.fee_state().instant_redemption_fee_bps(), 10_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::ERateAboveFull, location = fees)]
fun instant_redemption_fee_above_the_whole_amount_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_instant_redemption_fee(&env.registry, &auth, 10_001);
    abort
}

#[test]
fun updated_instant_redemption_fee_applies_to_the_next_redemption() {
    let (mut env, mut vault) = setup_vault(config());
    let mut shares = env.deposit(&mut vault, 1_000_000);
    let auth = env.owner_auth(&vault);
    vault.update_instant_redemption_fee(&env.registry, &auth, 100);

    env.scenario.next_tx(ALICE);
    let part = shares.split(500_000, env.scenario.ctx());
    let assets = env.redeem(&mut vault, part);
    assert_eq!(assets.value(), 495_000);
    assert_eq!(vault.total_collectable_fees(), 5_000);
    destroy(assets);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_replaces_fee_collectors_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_fee_collectors(&env.registry, &auth, two_collectors());

    assert_eq!(*vault.fee_state().fee_collectors(), two_collectors());
    assert!(vault.fee_state().performance_fee_recipients().is_empty());
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(
                object::id(&vault),
                b"update_fee_collectors".to_string(),
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun owner_replaces_performance_fee_recipients_with_one_event() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee_collectors(&env.registry, &auth, two_collectors());

    assert_eq!(*vault.fee_state().performance_fee_recipients(), two_collectors());
    assert!(vault.fee_state().fee_collectors().is_empty());
    assert_eq!(
        event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::config_updated_for_testing(
                object::id(&vault),
                b"update_performance_fee_collectors".to_string(),
            ),
        ],
    );
    destroy(vault);
    env.teardown();
}

#[test]
fun replacing_either_recipient_list_with_itself_emits_nothing() {
    let mut config = config();
    config.fee_collectors = two_collectors();
    config.performance_fee_recipients = one_collector(COLLECTOR);
    config.performance_fee_rate = 200_000;
    let (mut env, mut vault) = setup_vault(config);
    let auth = env.owner_auth(&vault);
    vault.update_fee_collectors(&env.registry, &auth, two_collectors());
    vault.update_performance_fee_collectors(&env.registry, &auth, one_collector(COLLECTOR));
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    destroy(vault);
    env.teardown();
}

#[test]
fun replaced_fee_collectors_receive_the_next_collection() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    let auth = env.owner_auth(&vault);
    vault.update_fee_collectors(&env.registry, &auth, one_collector(COLLECTOR));
    vault.collect_fees(&env.registry);
    // A single collector takes the whole 5,000, so no dust is left.
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.idle_assets(), 500_000);
    destroy(vault);
    env.teardown();
}

#[test]
fun replaced_performance_fee_recipients_receive_the_next_charge() {
    let (mut env, mut vault) = setup_gain(two_collectors());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee_collectors(&env.registry, &auth, one_collector(COLLECTOR));
    vault.charge_performance_fees(&env.registry, &env.clock);
    // A single recipient takes the whole 12,000.
    assert_eq!(vault.idle_assets(), 388_000);
    destroy(vault);
    env.teardown();
}

#[test]
fun address_listed_twice_as_a_fee_collector_is_paid_for_each_entry() {
    let (mut env, mut vault) = setup_pool(two_collectors());
    let auth = env.owner_auth(&vault);
    let twice = vector[fees::collector(COLLECTOR, 500_000), fees::collector(COLLECTOR, 500_000)];
    vault.update_fee_collectors(&env.registry, &auth, twice);
    vault.collect_fees(&env.registry);
    // Both halves of the 5,000 pool go to the same address.
    assert_eq!(vault.total_collectable_fees(), 0);
    assert_eq!(vault.idle_assets(), 500_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::ENoCollectors, location = fees)]
fun fee_collectors_cannot_be_replaced_with_an_empty_list() {
    let mut config = config();
    config.fee_collectors = two_collectors();
    let (mut env, mut vault) = setup_vault(config);
    let auth = env.owner_auth(&vault);
    vault.update_fee_collectors(&env.registry, &auth, vector[]);
    abort
}

#[test, expected_failure(abort_code = fees::ENoCollectors, location = fees)]
fun empty_fee_collector_list_cannot_be_set_again_as_empty() {
    // The list is empty from creation, so the replacement equals the current value.
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_fee_collectors(&env.registry, &auth, vector[]);
    abort
}

#[test, expected_failure(abort_code = fees::EInvalidPercentageTotal, location = fees)]
fun fee_collectors_must_total_the_whole() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_fee_collectors(&env.registry, &auth, vector[fees::collector(COLLECTOR, 999_999)]);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun vault_address_cannot_be_a_fee_collector() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    let collectors = one_collector(object::id_address(&vault));
    vault.update_fee_collectors(&env.registry, &auth, collectors);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun registry_address_cannot_be_a_fee_collector() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    let collectors = vector[
        fees::collector(COLLECTOR, 500_000),
        fees::collector(object::id_address(&env.registry), 500_000),
    ];
    vault.update_fee_collectors(&env.registry, &auth, collectors);
    abort
}

#[test, expected_failure(abort_code = fees::ENoCollectors, location = fees)]
fun performance_fee_recipients_cannot_be_replaced_with_an_empty_list() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee_collectors(&env.registry, &auth, vector[]);
    abort
}

#[test, expected_failure(abort_code = fees::EInvalidPercentageTotal, location = fees)]
fun performance_fee_recipients_must_total_the_whole() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee_collectors(
        &env.registry,
        &auth,
        vector[fees::collector(COLLECTOR, 999_999)],
    );
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun vault_address_cannot_be_a_performance_fee_recipient() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    let recipients = vector[
        fees::collector(COLLECTOR, 500_000),
        fees::collector(object::id_address(&vault), 500_000),
    ];
    vault.update_performance_fee_collectors(&env.registry, &auth, recipients);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun registry_address_cannot_be_a_performance_fee_recipient() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    let recipients = one_collector(object::id_address(&env.registry));
    vault.update_performance_fee_collectors(&env.registry, &auth, recipients);
    abort
}

#[test]
fun fee_settings_change_while_paused() {
    let (mut env, mut vault) = setup_vault(performance_config());
    env.owner_pauses(&mut vault);
    let auth = env.owner_auth(&vault);
    vault.update_performance_fee(&env.registry, &auth, 300_000);
    vault.update_instant_redemption_fee(&env.registry, &auth, 75);
    vault.update_fee_collectors(&env.registry, &auth, two_collectors());
    vault.update_performance_fee_collectors(&env.registry, &auth, one_collector(COLLECTOR));
    assert_eq!(event::events_by_type<ConfigUpdated<TEST_ASSET, TEST_SHARE>>().length(), 4);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun updating_the_performance_fee_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.update_performance_fee(&env.registry, &auth, 300_000);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun updating_the_instant_redemption_fee_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.update_instant_redemption_fee(&env.registry, &auth, 75);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun replacing_fee_collectors_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.update_fee_collectors(&env.registry, &auth, two_collectors());
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun replacing_performance_fee_recipients_through_a_retired_version_is_rejected() {
    let (mut env, mut vault) = setup_vault(config());
    let auth = env.owner_auth(&vault);
    env.retire_current_version();
    vault.update_performance_fee_collectors(&env.registry, &auth, two_collectors());
    abort
}

// === Creation: fee inputs ===

#[test]
fun creation_keeps_both_fee_recipient_lists() {
    let mut config = config();
    config.fee_collectors = two_collectors();
    config.performance_fee_recipients = one_collector(COLLECTOR);
    config.performance_fee_rate = 200_000;
    let (env, vault) = setup_vault(config);
    assert_eq!(*vault.fee_state().fee_collectors(), two_collectors());
    assert_eq!(*vault.fee_state().performance_fee_recipients(), one_collector(COLLECTOR));
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = fees::ENoPerformanceFeeRecipients, location = fees)]
fun creation_rejects_a_performance_fee_with_no_recipient() {
    let mut config = config();
    config.performance_fee_rate = 200_000;
    create_with(config);
}

#[test]
fun creation_accepts_a_timelock_delay_of_thirty_days() {
    let mut config = config();
    config.timelock_delay_ms = 30 * MS_PER_DAY;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::ETimelockDelayTooLong, location = vault)]
fun creation_rejects_a_timelock_delay_above_thirty_days() {
    let mut config = config();
    config.timelock_delay_ms = 30 * MS_PER_DAY + 1;
    create_with(config);
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun creation_rejects_the_vault_as_a_fee_collector() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let mut config = config();
    config.fee_collectors = one_collector(env.registry.derive_vault_address<TEST_SHARE>());
    let _vault = env.create(treasury, metadata, config);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun creation_rejects_the_registry_as_a_fee_collector() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let mut config = config();
    config.fee_collectors = one_collector(object::id_address(&env.registry));
    let _vault = env.create(treasury, metadata, config);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun creation_rejects_the_vault_as_a_performance_fee_recipient() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let mut config = config();
    config.performance_fee_recipients =
        one_collector(env.registry.derive_vault_address<TEST_SHARE>());
    let _vault = env.create(treasury, metadata, config);
    abort
}

#[test, expected_failure(abort_code = vault::EInvalidFeeRecipient, location = vault)]
fun creation_rejects_the_registry_as_a_performance_fee_recipient() {
    let (mut env, treasury, metadata) = setup(DECIMALS);
    let mut config = config();
    config.performance_fee_recipients = one_collector(object::id_address(&env.registry));
    config.performance_fee_rate = 200_000;
    let _vault = env.create(treasury, metadata, config);
    abort
}

// === Deposits while fees exceed assets ===

/// An empty vault that still owes 10,000 of fees: ALICE deposited 1,000,000 and redeemed
/// all of it at 1%. The Operator then deployed `lost` of the 10,000 left idle, and that
/// capital was reported worthless. BOB is the next sender.
fun setup_unpaid_fees(lost: u64): (Env, Vault<TEST_ASSET, TEST_SHARE>) {
    let mut config = config();
    config.instant_redemption_fee_bps = 100;
    let (mut env, mut vault) = setup_vault(config);
    let shares = env.deposit(&mut vault, 1_000_000);
    destroy(env.redeem(&mut vault, shares));
    assert_eq!(vault.total_supply(), 0);
    assert_eq!(vault.total_collectable_fees(), 10_000);
    if (lost > 0) {
        env.owner_registers(&mut vault, SUBACCOUNT);
        env.operator_deploys(&mut vault, SUBACCOUNT, lost);
        // A total loss is beyond the default bounds, so the Owner widens both.
        let auth = env.owner_auth(&vault);
        vault.set_aum_limits(&env.registry, &auth, 10_000, 10_000);
        vault.set_aum_cumulative_limits(&env.registry, &auth, 10_000, 10_000);
        env.operator_reports(&mut vault, 0);
    };
    env.scenario.next_tx(BOB);
    (env, vault)
}

#[test]
fun deposit_reopens_an_empty_vault_whose_assets_cover_its_fees() {
    let (mut env, mut vault) = setup_unpaid_fees(0);
    assert_eq!(vault.idle_assets(), 10_000);
    let shares = env.deposit(&mut vault, 1_000_000);
    // The fees stay covered by what the earlier holder left, so the deposit keeps its value.
    assert_eq!(shares.value(), 1_000_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test]
fun deposit_reopens_an_empty_vault_whose_deployed_capital_covers_its_fees() {
    let (mut env, mut vault) = setup_unpaid_fees(0);
    env.owner_registers(&mut vault, SUBACCOUNT);
    env.operator_deploys(&mut vault, SUBACCOUNT, 10_000);
    // Nothing is idle: the 10,000 of fees are covered by deployed capital alone.
    assert_eq!(vault.idle_assets(), 0);
    assert_eq!(vault.deployed_aum(), 10_000);
    env.scenario.next_tx(BOB);
    let shares = env.deposit(&mut vault, 1_000_000);
    assert_eq!(shares.value(), 1_000_000);
    assert_eq!(vault.total_assets(&env.registry), 1_000_000);
    destroy(shares);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EFeePoolExceedsAssets, location = vault)]
fun deposit_into_an_empty_vault_one_unit_short_of_its_fees_is_rejected() {
    let (mut env, mut vault) = setup_unpaid_fees(1);
    assert_eq!(vault.idle_assets() + vault.deployed_aum(), 9_999);
    // Priced at par, the deposit would be worth one unit less at once.
    let _shares = env.deposit(&mut vault, 1_000_000);
    abort
}

#[test, expected_failure(abort_code = vault::EFeePoolExceedsAssets, location = vault)]
fun deposit_into_an_empty_vault_that_lost_the_capital_behind_its_fees_is_rejected() {
    let (mut env, mut vault) = setup_unpaid_fees(10_000);
    assert_eq!(vault.idle_assets() + vault.deployed_aum(), 0);
    let _shares = env.deposit(&mut vault, 1_000_000);
    abort
}

// === Ledger invariants under random operations ===

/// Deterministic pseudo-random numbers, so that a failing walk can be replayed.
fun next_random(seed: &mut u64): u64 {
    let x = ((*seed as u128) * 6364136223846793005 + 1442695040888963407) & 0xFFFFFFFFFFFFFFFF;
    *seed = x as u64;
    (x >> 33) as u64
}

/// Random walk over deposit, exit, queue, capital movement, reports and fees.
/// Every step is guarded so that it should not abort; the invariants are checked after each.
fun walk(seed0: u64, steps: u64, queue: bool, instant_fee_bps: u64) {
    let mut config = config();
    config.instant_redemption_fee_bps = instant_fee_bps;
    config.fee_collectors = one_collector(COLLECTOR);
    config.performance_fee_recipients = one_collector(OTHER_COLLECTOR);
    config.performance_fee_rate = 200_000;
    config.watermark_window_ms = MS_PER_DAY;
    config.cooldown_ms = 0;
    config.fulfillment_window_ms = 0;
    let (mut env, mut vault) = setup_vault(config);
    env.owner_registers(&mut vault, SUBACCOUNT);
    if (queue) env.owner_attaches_queue(&mut vault);

    let actors = vector[ALICE, BOB];
    let mut wallets = vector[
        coin::zero<TEST_SHARE>(env.scenario.ctx()),
        coin::zero<TEST_SHARE>(env.scenario.ctx()),
    ];
    let mut requests = vector<WithdrawalRequest<TEST_SHARE>>[];
    let mut request_owners = vector<u64>[];
    let (mut seed, mut next_request_id, mut now, mut i) = (seed0, 0, 0, 0);
    // Money that entered and left the ledger, to compare with idle at the end.
    let (mut money_in, mut money_out) = (0u128, 0u128);

    while (i < steps) {
        let op = next_random(&mut seed) % 10;
        let who = next_random(&mut seed) % 2;
        let (a0, s0) = (vault.total_assets(&env.registry), vault.total_supply());
        let idle0 = vault.idle_assets();
        let gross0 = (idle0 as u128) + (vault.deployed_aum() as u128);
        let covered0 = (vault.total_collectable_fees() as u128) <= gross0;
        let mut holder_step = false;
        let mut lowering_report = false;

        if (op == 0 || op == 1) {
            let amount = 1 + next_random(&mut seed) % 10_000_000;
            let priced = if (s0 == 0) covered0 else a0 > 0;
            let previewed = if (priced) vault.preview_deposit(&env.registry, amount) else 0;
            if (priced && previewed > 0) {
                env.scenario.next_tx(actors[who]);
                let minted = env.deposit(&mut vault, amount);
                assert_eq!(minted.value(), previewed);
                assert_eq!(vault.idle_assets(), idle0 + amount);
                // What was just minted is never worth more than what was paid.
                let (value, _) = vault.preview_redemption(&env.registry, minted.value(), false);
                assert!(value <= amount);
                wallets.borrow_mut(who).join(minted);
                money_in = money_in + (amount as u128);
                holder_step = true;
            };
        } else if (op == 2) {
            let held = wallets[who].value();
            if (held > 0 && a0 > 0) {
                let part = 1 + next_random(&mut seed) % held;
                if (!queue) {
                    let (_, net) = vault.preview_redemption(&env.registry, part, true);
                    if (net > 0 && net <= idle0) {
                        env.scenario.next_tx(actors[who]);
                        let piece = wallets.borrow_mut(who).split(part, env.scenario.ctx());
                        let out = env.redeem(&mut vault, piece);
                        assert_eq!(out.value(), net);
                        money_out = money_out + (net as u128);
                        destroy(out);
                        holder_step = true;
                    };
                } else {
                    env.scenario.next_tx(actors[who]);
                    let piece = wallets.borrow_mut(who).split(part, env.scenario.ctx());
                    let request = env.request_to(
                        &mut vault,
                        piece,
                        next_request_id,
                        actors[who],
                        option::none(),
                    );
                    next_request_id = next_request_id + 1;
                    requests.push_back(request);
                    request_owners.push_back(who);
                };
            };
        } else if (op == 3) {
            if (!requests.is_empty()) {
                let k = next_random(&mut seed) % requests.length();
                let request = requests.swap_remove(k);
                let owner = request_owners.swap_remove(k);
                let gross = if (a0 > 0) {
                    let (gross, _) = vault.preview_redemption(
                        &env.registry,
                        request.shares(),
                        false,
                    );
                    gross
                } else 0;
                if (next_random(&mut seed) % 3 == 0 || gross == 0 || gross > idle0) {
                    env.scenario.next_tx(actors[owner]);
                    let back = env.cancel(&mut vault, request);
                    wallets.borrow_mut(owner).join(back);
                } else {
                    env.scenario.next_tx(BOB);
                    env.finalize(&mut vault, request);
                    assert_eq!(vault.idle_assets(), idle0 - gross);
                    money_out = money_out + (gross as u128);
                    holder_step = true;
                };
            };
        } else if (op == 4) {
            if (idle0 > 0) {
                let amount = 1 + next_random(&mut seed) % idle0;
                env.operator_deploys(&mut vault, SUBACCOUNT, amount);
                money_out = money_out + (amount as u128);
            };
        } else if (op == 5) {
            let deployed = vault.deployed_aum();
            if (deployed > 0) {
                let amount = 1 + next_random(&mut seed) % deployed;
                env.operator_returns(&mut vault, amount);
                money_in = money_in + (amount as u128);
            };
        } else if (op == 6) {
            let deployed = vault.deployed_aum();
            if (deployed > 0) {
                let owner = env.owner_auth(&vault);
                vault.set_aum_cumulative_limits(&env.registry, &owner, 10_000, 10_000);
                let up = next_random(&mut seed) % 3 != 0;
                let bound = if (up) deployed / 10 else deployed / 20;
                let delta = next_random(&mut seed) % (bound + 1);
                let reported = if (up) deployed + delta else deployed - delta;
                lowering_report = !up;
                env.operator_reports(&mut vault, reported);
            };
        } else if (op == 7) {
            now = now + next_random(&mut seed) % (10 * MS_PER_DAY);
            env.advance_to(now);
            env.scenario.next_tx(BOB);
            vault.charge_management_fee(&env.registry, &env.clock);
        } else if (op == 8) {
            let state = vault.fee_state();
            let elapsed = env.clock.timestamp_ms() - state.watermark_updated_ms();
            if (s0 > 0 && a0 > 0 && elapsed >= state.watermark_window_ms()) {
                let watermark = state.high_watermark();
                if (vault.share_price(&env.registry) > watermark) {
                    let fee = fees::performance_fee(
                        a0,
                        s0,
                        watermark,
                        DECIMALS,
                        state.performance_fee_rate(),
                    );
                    if (fee <= idle0) {
                        env.scenario.next_tx(BOB);
                        vault.charge_performance_fees(&env.registry, &env.clock);
                        assert_eq!(vault.idle_assets(), idle0 - fee);
                        assert!(vault.fee_state().high_watermark() > watermark);
                        money_out = money_out + (fee as u128);
                    };
                };
            };
        } else {
            let pool = vault.total_collectable_fees();
            if (pool > 0 && pool <= idle0) {
                env.scenario.next_tx(BOB);
                vault.collect_fees(&env.registry);
                assert_eq!(vault.total_collectable_fees(), 0);
                assert_eq!(vault.total_assets(&env.registry), a0);
                money_out = money_out + (pool as u128);
            };
        };

        // --- invariants ---
        let (idle, deployed, pool) = (
            vault.idle_assets() as u128,
            vault.deployed_aum() as u128,
            vault.total_collectable_fees() as u128,
        );
        let (a1, s1) = (vault.total_assets(&env.registry), vault.total_supply());
        // NAV = max(0, idle + deployed - pool)
        assert_eq!(a1, if (idle + deployed >= pool) idle + deployed - pool else 0);
        // idle is exactly the money that entered minus the money that left
        assert_eq!(idle, money_in - money_out);
        // escrow and supply
        let mut escrowed = 0;
        requests.do_ref!(|request| escrowed = escrowed + request.shares());
        assert_eq!(vault.pending_shares(), escrowed);
        assert_eq!(vault.pending_requests(), requests.length());
        assert_eq!(s1, wallets[0].value() + wallets[1].value() + escrowed);
        // A deposit, redemption or finalization never lowers the price for the others.
        if (holder_step && s0 > 0 && s1 > 0) {
            assert!(a1 * (s0 as u128) >= a0 * (s1 as u128));
        };
        // only a lowering report can leave the pool above the assets
        if (covered0 && !lowering_report) assert!(pool <= idle + deployed);
        i = i + 1;
    };

    // Wind down: cancel every request, return all deployed capital, everyone leaves.
    while (!requests.is_empty()) {
        let request = requests.pop_back();
        let owner = request_owners.pop_back();
        env.scenario.next_tx(actors[owner]);
        let back = env.cancel(&mut vault, request);
        wallets.borrow_mut(owner).join(back);
    };
    requests.destroy_empty();
    if (queue) env.owner_detaches_queue(&mut vault);
    let deployed = vault.deployed_aum();
    if (deployed > 0) env.operator_returns(&mut vault, deployed);
    let mut who = 0;
    while (who < 2) {
        let wallet = wallets.pop_back();
        if (wallet.value() > 0 && vault.total_assets(&env.registry) > 0) {
            let (_, net) = vault.preview_redemption(&env.registry, wallet.value(), true);
            if (net > 0) {
                env.scenario.next_tx(actors[1 - who]);
                destroy(env.redeem(&mut vault, wallet));
            } else destroy(wallet);
        } else destroy(wallet);
        who = who + 1;
    };
    wallets.destroy_empty();
    // With every share burned, what is left in idle is exactly the fee pool.
    if (vault.total_supply() == 0) {
        assert_eq!(vault.total_assets(&env.registry), 0);
        assert_eq!(vault.idle_assets(), vault.total_collectable_fees());
    };
    destroy(vault);
    env.teardown();
}

#[test]
fun walk_seed_1() {
    walk(1, 600, false, 0);
}

#[test]
fun walk_seed_2() {
    walk(2, 600, false, 0);
}

#[test]
fun walk_seed_3() {
    walk(3, 600, false, 0);
}

#[test]
fun walk_seed_11() {
    walk(11, 600, false, 37);
}

#[test]
fun walk_seed_12() {
    walk(12, 600, false, 3333);
}

#[test]
fun walk_seed_13() {
    walk(13, 600, false, 1);
}

#[test]
fun walk_seed_21() {
    walk(21, 600, true, 0);
}

#[test]
fun walk_seed_22() {
    walk(22, 600, true, 50);
}

#[test]
fun walk_seed_23() {
    walk(23, 600, true, 0);
}

#[test]
fun walk_seed_31() {
    walk(31, 600, false, 10000);
}

#[test]
fun walk_seed_32() {
    walk(32, 600, true, 0);
}

#[test]
fun walk_seed_33() {
    walk(33, 600, false, 500);
}
