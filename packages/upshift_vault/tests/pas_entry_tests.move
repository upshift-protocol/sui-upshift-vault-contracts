#[test_only]
module upshift_vault::pas_entry_tests;

use pas::{
    account::{Self, Account},
    namespace::{Self, Namespace},
    policy::{Self, Policy},
    request::Request,
    send_funds,
    templates::{Self, Templates},
    unlock_funds::UnlockFunds
};
use std::{type_name, u64, unit_test::{assert_eq, destroy}};
use sui::{
    balance::{Self, Balance},
    clock::{Self, Clock},
    coin::{Self, Coin, TreasuryCap},
    coin_registry::{Self, Currency, MetadataCap},
    event,
    test_scenario::{Self as ts, Scenario},
    vec_set
};
use upshift_vault::{
    coin_entry,
    events::{
        Self,
        AllocationUpdated,
        Deposited,
        DepositedSet,
        PasVaultCreated,
        SharesSeized,
        VaultCreated,
        WithdrawalCancelled,
        WithdrawalFinalized,
    },
    fees,
    pas_entry::{Self, ShareClawbackApproval, ShareTransferApproval, ShareUnlockApproval},
    pas_state,
    registry::{Self, Registry},
    roles::{OwnerRole, ProtocolAdminRole, VaultCreatorRole},
    vault::{Self, Vault},
    vault_params::{Self, VaultParams},
    versioning,
    withdrawal::WithdrawalRequest
};

const ADMIN: address = @0xA;
const OWNER: address = @0xB;
const OPERATOR: address = @0xC;
const ALICE: address = @0xD;
const BOB: address = @0xE;
const PAYOUT: address = @0xF;

const DECIMALS: u8 = 6;
const MS_PER_DAY: u64 = 86_400_000;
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
}

/// Shared state of one test. The Registry, Namespace and Templates stay taken for the whole
/// scenario.
public struct Env {
    scenario: Scenario,
    registry: Registry,
    clock: Clock,
    asset_currency: Currency<TEST_ASSET>,
    share_currency: Currency<TEST_SHARE>,
    namespace: Namespace,
    templates: Templates,
}

/// The defaults of the Coin vault tests: no minimum, no caps and no instant fee.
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
    }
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
            vector[],
            vector[],
        ),
    )
}

/// Register both currencies, publish the Registry, make ADMIN a vault creator and set up
/// PAS's Namespace and Templates. Returns the zero-supply share capabilities.
fun setup(): (Env, TreasuryCap<TEST_SHARE>, MetadataCap<TEST_SHARE>) {
    let mut scenario = ts::begin(@0x0);
    let mut coin_registry = coin_registry::create_coin_data_registry_for_testing(scenario.ctx());
    let (asset_init, asset_treasury) = coin_registry.new_currency<TEST_ASSET>(
        DECIMALS,
        b"AST".to_string(),
        b"Test Asset".to_string(),
        b"".to_string(),
        b"".to_string(),
        scenario.ctx(),
    );
    let (asset_currency, asset_metadata) = asset_init.finalize_unwrap_for_testing(scenario.ctx());
    let (share_init, treasury) = coin_registry.new_currency<TEST_SHARE>(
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
    namespace::init_for_testing(scenario.ctx());
    scenario.next_tx(ADMIN);
    let mut namespace = scenario.take_shared<Namespace>();
    let publisher = sui::package::test_publish(@pas.to_id(), scenario.ctx());
    namespace.setup(&publisher);
    templates::setup(&mut namespace);
    destroy(publisher);

    registry::init_for_testing(scenario.ctx());
    scenario.next_tx(ADMIN);
    let mut registry = scenario.take_shared<Registry>();
    let templates = scenario.take_shared<Templates>();
    let admin = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_vault_creator(&admin, ADMIN);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(START_MS);
    // Start creation in its own transaction so that it sees only its own events.
    scenario.next_tx(ADMIN);
    let env = Env {
        scenario,
        registry,
        clock,
        asset_currency,
        share_currency,
        namespace,
        templates,
    };
    (env, treasury, metadata)
}

/// An unshared PAS vault and its Policy built from `config`.
fun setup_pas_vault(
    config: Config,
): (Env, Vault<TEST_ASSET, TEST_SHARE>, Policy<Balance<TEST_SHARE>>) {
    let (mut env, treasury, metadata) = setup();
    let (vault, policy) = env.create(treasury, metadata, config);
    env.scenario.next_tx(ALICE);
    (env, vault, policy)
}

fun teardown(env: Env) {
    let Env { scenario, registry, clock, asset_currency, share_currency, namespace, templates } =
        env;
    ts::return_shared(registry);
    ts::return_shared(namespace);
    ts::return_shared(templates);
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
): (Vault<TEST_ASSET, TEST_SHARE>, Policy<Balance<TEST_SHARE>>) {
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let (mut vault, policy) = pas_entry::create_vault(
        &mut env.registry,
        &mut env.namespace,
        &mut env.templates,
        treasury,
        metadata,
        &env.asset_currency,
        &env.share_currency,
        &auth,
        config.build(),
        &env.clock,
        env.scenario.ctx(),
    );
    // The nominated Owner accepts in a transaction of its own; the creator sends the next one.
    if (vault.roles().pending_owner().is_some()) {
        let creator = env.scenario.ctx().sender();
        env.scenario.next_tx(config.owner);
        vault.accept_owner(&env.registry, &env.clock, env.scenario.ctx());
        env.scenario.next_tx(creator);
    };
    (vault, policy)
}

/// Simulate a later package having retired this one.
fun retire_current_version(env: &mut Env) {
    env.registry.set_min_version_for_testing(versioning::breaking_version!() + 1);
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun create_vault_aborts_for_a_retired_version() {
    let (mut env, treasury, metadata) = setup();
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    env.retire_current_version();
    let e = &mut env;
    let (vault, policy) = pas_entry::create_vault(
        &mut e.registry,
        &mut e.namespace,
        &mut e.templates,
        treasury,
        metadata,
        &e.asset_currency,
        &e.share_currency,
        &auth,
        config().build(),
        &e.clock,
        e.scenario.ctx(),
    );
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, allow(lint(collection_equality))]
fun create_vault_sets_three_approvals() {
    let (env, vault, policy) = setup_pas_vault(config());
    assert_eq!(
        policy.required_approvals(b"send_funds".to_string()),
        vec_set::singleton(type_name::with_defining_ids<ShareTransferApproval<TEST_SHARE>>()),
    );
    assert_eq!(
        policy.required_approvals(b"unlock_funds".to_string()),
        vec_set::singleton(type_name::with_defining_ids<ShareUnlockApproval<TEST_SHARE>>()),
    );
    assert_eq!(
        policy.required_approvals(b"clawback_funds".to_string()),
        vec_set::singleton(type_name::with_defining_ids<ShareClawbackApproval<TEST_SHARE>>()),
    );
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun create_vault_marks_the_vault_pas_with_an_empty_list() {
    let (env, vault, policy) = setup_pas_vault(config());
    assert_eq!(pas_entry::is_pas(&vault), true);
    assert_eq!(pas_entry::is_listed(&vault, ALICE), false);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 0);
    assert_eq!(deposited, 0);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun create_vault_emits_pas_vault_created() {
    let (mut env, treasury, metadata) = setup();
    // The creator is the nominated Owner, so creation's events are not followed by acceptance.
    let mut config = config();
    config.owner = env.scenario.ctx().sender();
    let (vault, policy) = env.create(treasury, metadata, config);
    assert_eq!(
        event::events_by_type<PasVaultCreated<TEST_ASSET, TEST_SHARE>>(),
        vector[events::pas_vault_created_for_testing(object::id(&vault), object::id(&policy))],
    );
    assert_eq!(event::events_by_type<VaultCreated<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

fun create_and_share(
    env: &mut Env,
    treasury: TreasuryCap<TEST_SHARE>,
    metadata: MetadataCap<TEST_SHARE>,
): (ID, ID) {
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    pas_entry::create_vault_and_share(
        &mut env.registry,
        &mut env.namespace,
        &mut env.templates,
        treasury,
        metadata,
        &env.asset_currency,
        &env.share_currency,
        &auth,
        config().build(),
        &env.clock,
        env.scenario.ctx(),
    )
}

/// A Coin vault from the same Registry, as the Coin entry points create it.
fun create_coin_vault(
    env: &mut Env,
    treasury: TreasuryCap<TEST_SHARE>,
    metadata: MetadataCap<TEST_SHARE>,
): Vault<TEST_ASSET, TEST_SHARE> {
    let auth = env.registry.auth<VaultCreatorRole>(env.scenario.ctx());
    let mut vault = coin_entry::create_vault(
        &mut env.registry,
        treasury,
        metadata,
        &env.asset_currency,
        &env.share_currency,
        &auth,
        config().build(),
        &env.clock,
        env.scenario.ctx(),
    );
    let creator = env.scenario.ctx().sender();
    env.scenario.next_tx(OWNER);
    vault.accept_owner(&env.registry, &env.clock, env.scenario.ctx());
    env.scenario.next_tx(creator);
    vault
}

#[test]
fun create_vault_and_share_returns_both_ids() {
    let (mut env, treasury, metadata) = setup();
    let (vault_id, policy_id) = env.create_and_share(treasury, metadata);
    assert_eq!(vault_id, vault::derive_address<TEST_SHARE>(&env.registry).to_id());
    assert_eq!(policy_id, env.namespace.policy_address<Balance<TEST_SHARE>>().to_id());
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun share_vault_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let vault = env.create_coin_vault(treasury, metadata);
    let mut other_treasury = coin::create_treasury_cap_for_testing<TEST_SHARE>(env.scenario.ctx());
    let (policy, policy_cap) = policy::new_for_currency(
        &mut env.namespace,
        &mut other_treasury,
        true,
    );
    destroy(policy_cap);
    destroy(other_treasury);
    pas_entry::share_vault(vault, policy, &env.registry);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun share_vault_aborts_for_a_retired_version() {
    let (mut env, vault, policy) = setup_pas_vault(config());
    env.retire_current_version();
    pas_entry::share_vault(vault, policy, &env.registry);
    env.teardown();
}

// === Coin entries reject PAS vaults ===

#[test, expected_failure(abort_code = vault::EPasVault)]
fun coin_share_vault_rejects_a_pas_vault() {
    let (env, vault, policy) = setup_pas_vault(config());
    coin_entry::share_vault(vault, &env.registry);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPasVault)]
fun coin_deposit_rejects_a_pas_vault() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let payment = coin::mint_for_testing<TEST_ASSET>(1_000, env.scenario.ctx());
    let shares = coin_entry::deposit(&mut vault, &env.registry, payment, env.scenario.ctx());
    destroy(shares);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPasVault)]
fun coin_deposit_checked_rejects_a_pas_vault() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let payment = coin::mint_for_testing<TEST_ASSET>(1_000, env.scenario.ctx());
    let shares = coin_entry::deposit_checked(
        &mut vault,
        &env.registry,
        payment,
        0,
        env.scenario.ctx(),
    );
    destroy(shares);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPasVault)]
fun coin_redeem_rejects_a_pas_vault() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let shares = coin::mint_for_testing<TEST_SHARE>(1_000, env.scenario.ctx());
    let assets = coin_entry::redeem(&mut vault, &env.registry, shares, env.scenario.ctx());
    destroy(assets);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPasVault)]
fun coin_redeem_checked_rejects_a_pas_vault() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let shares = coin::mint_for_testing<TEST_SHARE>(1_000, env.scenario.ctx());
    let assets = coin_entry::redeem_checked(
        &mut vault,
        &env.registry,
        shares,
        0,
        env.scenario.ctx(),
    );
    destroy(assets);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

/// No queue is attached, yet EPasVault comes first.
#[test, expected_failure(abort_code = vault::EPasVault)]
fun coin_request_withdrawal_rejects_a_pas_vault() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let shares = coin::mint_for_testing<TEST_SHARE>(1_000, env.scenario.ctx());
    let request = coin_entry::request_withdrawal(
        &mut vault,
        &env.registry,
        shares,
        1,
        ALICE,
        option::none(),
        &env.clock,
        env.scenario.ctx(),
    );
    destroy(request);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::EPasVault)]
fun coin_cancel_withdrawal_rejects_a_pas_vault() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.attach_withdrawal_queue(&env.registry, &auth);
    let request = vault.request_withdrawal(
        &env.registry,
        balance::create_for_testing<TEST_SHARE>(1_000),
        OWNER,
        1,
        OWNER,
        option::none(),
        &env.clock,
    );
    let shares = coin_entry::cancel_withdrawal(
        &mut vault,
        &env.registry,
        request,
        env.scenario.ctx(),
    );
    destroy(shares);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

// === List settings and deposit ===

/// The Owner sets the address's allocation; the next sender is ALICE.
fun allow(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>, addr: address, bps: u64) {
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_allowed(vault, &env.registry, &auth, addr, bps);
    env.scenario.next_tx(ALICE);
}

/// The current sender pays `amount` assets into the receiver's account.
fun pas_deposit(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    receiver: &Account,
    amount: u64,
) {
    let payment = coin::mint_for_testing<TEST_ASSET>(amount, env.scenario.ctx());
    pas_entry::deposit(vault, &env.registry, payment, receiver, 0, env.scenario.ctx());
}

/// A PAS vault with the given deposit cap.
fun setup_capped(
    deposit_cap: u64,
): (Env, Vault<TEST_ASSET, TEST_SHARE>, Policy<Balance<TEST_SHARE>>) {
    let mut config = config();
    config.deposit_cap = deposit_cap;
    setup_pas_vault(config)
}

#[test]
fun set_allowed_lists_and_emits() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_allowed(&mut vault, &env.registry, &auth, ALICE, 5_000);
    assert_eq!(pas_entry::is_listed(&vault, ALICE), true);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 5_000);
    assert_eq!(deposited, 0);
    assert_eq!(
        event::events_by_type<AllocationUpdated<TEST_ASSET, TEST_SHARE>>(),
        vector[events::allocation_updated_for_testing(object::id(&vault), ALICE, 5_000)],
    );
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun set_allowed_to_zero_keeps_deposited() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let account = account::create(&mut env.namespace, ALICE);
    env.pas_deposit(&mut vault, &account, 100);
    env.allow(&mut vault, ALICE, 0);
    assert_eq!(pas_entry::is_listed(&vault, ALICE), false);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 0);
    assert_eq!(deposited, 100);
    env.allow(&mut vault, ALICE, 5_000);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 5_000);
    assert_eq!(deposited, 100);
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun setting_an_unchanged_allocation_emits_nothing() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_allowed(&mut vault, &env.registry, &auth, ALICE, 5_000);
    pas_entry::set_allowed(&mut vault, &env.registry, &auth, ALICE, 5_000);
    assert_eq!(event::events_by_type<AllocationUpdated<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

/// Zero for an address that was never listed adds no entry, so it has no deposits to set.
#[test, expected_failure(abort_code = pas_entry::ENoAllocation)]
fun set_allowed_to_zero_adds_no_entry() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_allowed(&mut vault, &env.registry, &auth, ALICE, 0);
    assert_eq!(event::events_by_type<AllocationUpdated<TEST_ASSET, TEST_SHARE>>().length(), 0);
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 42);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_state::EInvalidBps)]
fun set_allowed_above_full_aborts() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_001);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun set_deposited_overwrites_and_emits() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 5_000);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 42);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 5_000);
    assert_eq!(deposited, 42);
    assert_eq!(
        event::events_by_type<DepositedSet<TEST_ASSET, TEST_SHARE>>(),
        vector[events::deposited_set_for_testing(object::id(&vault), ALICE, 42)],
    );
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun setting_unchanged_deposits_emits_nothing() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 5_000);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 42);
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 42);
    assert_eq!(event::events_by_type<DepositedSet<TEST_ASSET, TEST_SHARE>>().length(), 1);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENoAllocation)]
fun set_deposited_unknown_address_aborts() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 42);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun deposit_counts_against_the_receiver() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let account = account::create(&mut env.namespace, ALICE);
    env.pas_deposit(&mut vault, &account, 1_000);
    assert_eq!(vault.total_supply(), 1_000);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 10_000);
    assert_eq!(deposited, 1_000);
    let deposits = event::events_by_type<Deposited<TEST_ASSET, TEST_SHARE>>();
    assert_eq!(deposits.length(), 1);
    assert_eq!(
        deposits[0],
        events::deposited_for_testing(object::id(&vault), ALICE, ALICE, 1_000, 1_000, 1_000, 1_000),
    );
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun deposit_counts_the_receiver_not_the_payer() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, BOB, 10_000);
    let account = account::create(&mut env.namespace, ALICE);
    env.scenario.next_tx(BOB);
    env.pas_deposit(&mut vault, &account, 1_000);
    let (_, alice) = pas_entry::allocation(&vault, ALICE);
    let (_, bob) = pas_entry::allocation(&vault, BOB);
    assert_eq!(alice, 1_000);
    assert_eq!(bob, 0);
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun deposit_rejects_an_unlisted_payer() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let account = account::create(&mut env.namespace, ALICE);
    env.scenario.next_tx(BOB);
    env.pas_deposit(&mut vault, &account, 1_000);
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun deposit_rejects_an_unlisted_receiver() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let account = account::create(&mut env.namespace, BOB);
    env.pas_deposit(&mut vault, &account, 1_000);
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_state::EAboveAllocation)]
fun deposit_above_allocation_aborts() {
    let (mut env, mut vault, policy) = setup_capped(1_000_000);
    env.allow(&mut vault, ALICE, 5_000);
    let account = account::create(&mut env.namespace, ALICE);
    env.pas_deposit(&mut vault, &account, 500_001);
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun deposit_at_the_allocation_is_accepted() {
    let (mut env, mut vault, policy) = setup_capped(1_000_000);
    env.allow(&mut vault, ALICE, 5_000);
    let account = account::create(&mut env.namespace, ALICE);
    env.pas_deposit(&mut vault, &account, 500_000);
    let (_, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(deposited, 500_000);
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun deposit_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let mut vault = env.create_coin_vault(treasury, metadata);
    let account = account::create(&mut env.namespace, ALICE);
    env.pas_deposit(&mut vault, &account, 1_000);
    destroy(account);
    destroy(vault);
    env.teardown();
}

// === Redeem, request, cancel and finalize ===

/// The sender pays `amount` assets into a new account of `owner`; the account is shared and
/// taken again in the next transaction, which makes its balance withdrawable.
fun fund(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    owner: address,
    amount: u64,
): Account {
    let account = account::create(&mut env.namespace, owner);
    env.pas_deposit(vault, &account, amount);
    account.share();
    let sender = env.scenario.ctx().sender();
    env.scenario.next_tx(sender);
    env.scenario.take_shared_by_id<Account>(env.namespace.account_address(owner).to_id())
}

/// Unlock `amount` shares from the account with the sender's authority.
fun unlock(
    env: &mut Env,
    account: &mut Account,
    amount: u64,
): Request<UnlockFunds<Balance<TEST_SHARE>>> {
    let auth = account::new_auth(env.scenario.ctx());
    account.unlock_balance<TEST_SHARE>(&auth, amount, env.scenario.ctx())
}

/// The Owner attaches the withdrawal queue; the next sender is ALICE.
fun attach_queue(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>) {
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.attach_withdrawal_queue(&env.registry, &auth);
    env.scenario.next_tx(ALICE);
}

/// The sender escrows `amount` shares of the account in request 1, paid out to PAYOUT.
fun request(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    policy: &Policy<Balance<TEST_SHARE>>,
    account: &mut Account,
    amount: u64,
): WithdrawalRequest<TEST_SHARE> {
    let unlocked = env.unlock(account, amount);
    pas_entry::request_withdrawal(
        vault,
        &env.registry,
        policy,
        unlocked,
        1,
        PAYOUT,
        option::none(),
        &env.clock,
    )
}

/// Redeem an unlocked request as the sender and return the assets.
fun redeem(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    policy: &Policy<Balance<TEST_SHARE>>,
    unlocked: Request<UnlockFunds<Balance<TEST_SHARE>>>,
): Coin<TEST_ASSET> {
    pas_entry::redeem(vault, &env.registry, policy, unlocked, 0, env.scenario.ctx())
}

/// Past the cooldown of a request made at the start.
fun pass_cooldown(env: &mut Env) {
    env.clock.set_for_testing(START_MS + MS_PER_DAY);
}

#[test]
fun redeem_burns_and_lowers_deposited() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let unlocked = env.unlock(&mut account, 400);
    let assets = env.redeem(&mut vault, &policy, unlocked);
    assert_eq!(assets.value(), 400);
    assert_eq!(vault.total_supply(), 600);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 10_000);
    assert_eq!(deposited, 600);
    destroy(assets);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun redeem_releases_the_gross_allocation() {
    let mut config = config();
    config.instant_redemption_fee_bps = 1_000;
    let (mut env, mut vault, policy) = setup_pas_vault(config);
    env.allow(&mut vault, ALICE, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let unlocked = env.unlock(&mut account, 400);
    let assets = env.redeem(&mut vault, &policy, unlocked);
    assert_eq!(assets.value(), 360);
    let (_, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(deposited, 600);
    destroy(assets);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun redeem_stops_deposited_at_zero() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 100);
    env.scenario.next_tx(ALICE);
    let unlocked = env.unlock(&mut account, 400);
    let assets = env.redeem(&mut vault, &policy, unlocked);
    let (_, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(deposited, 0);
    destroy(assets);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun redeem_rejects_a_delisted_holder() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    env.allow(&mut vault, ALICE, 0);
    let unlocked = env.unlock(&mut account, 400);
    let assets = env.redeem(&mut vault, &policy, unlocked);
    destroy(assets);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun redeem_from_an_object_account_needs_the_sender_listed() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let mut uid = object::new(env.scenario.ctx());
    let owner = uid.to_address();
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, owner, 10_000);
    let mut account = env.fund(&mut vault, owner, 1_000);
    env.scenario.next_tx(BOB);
    let auth = account::new_auth_as_object(&mut uid);
    let unlocked = account.unlock_balance<TEST_SHARE>(&auth, 400, env.scenario.ctx());
    let assets = env.redeem(&mut vault, &policy, unlocked);
    destroy(assets);
    uid.delete();
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun redeem_from_an_object_account_with_the_sender_listed() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let mut uid = object::new(env.scenario.ctx());
    let owner = uid.to_address();
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, owner, 10_000);
    env.allow(&mut vault, BOB, 10_000);
    let mut account = env.fund(&mut vault, owner, 1_000);
    env.scenario.next_tx(BOB);
    let auth = account::new_auth_as_object(&mut uid);
    let unlocked = account.unlock_balance<TEST_SHARE>(&auth, 400, env.scenario.ctx());
    let assets = env.redeem(&mut vault, &policy, unlocked);
    assert_eq!(assets.value(), 400);
    let (_, held) = pas_entry::allocation(&vault, owner);
    let (_, bob) = pas_entry::allocation(&vault, BOB);
    assert_eq!(held, 600);
    assert_eq!(bob, 0);
    destroy(assets);
    uid.delete();
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun request_withdrawal_escrows_from_the_account() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    assert_eq!(request.owner(), ALICE);
    assert_eq!(request.shares(), 300);
    assert_eq!(request.payout(), PAYOUT);
    assert_eq!(vault.pending_shares(), 300);
    destroy(request);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun request_withdrawal_rejects_an_unlisted_payout() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    destroy(request);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun request_withdrawal_rejects_a_delisted_owner() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    env.allow(&mut vault, ALICE, 0);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    destroy(request);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun cancel_returns_shares_to_the_owner_account() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    let request_id = object::id(&request);
    pas_entry::cancel_withdrawal(&mut vault, &env.registry, request, &account, env.scenario.ctx());
    assert_eq!(vault.pending_shares(), 0);
    assert_eq!(
        event::events_by_type<WithdrawalCancelled<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_cancelled_for_testing(
                object::id(&vault),
                request_id,
                ALICE,
                300,
                1_000,
                1_000,
            ),
        ],
    );
    ts::return_shared(account);
    env.scenario.next_tx(ALICE);
    let mut account = env
        .scenario
        .take_shared_by_id<Account>(env.namespace.account_address(ALICE).to_id());
    let unlocked = env.unlock(&mut account, 1_000);
    let again = pas_entry::request_withdrawal(
        &mut vault,
        &env.registry,
        &policy,
        unlocked,
        2,
        PAYOUT,
        option::none(),
        &env.clock,
    );
    assert_eq!(vault.pending_shares(), 1_000);
    destroy(again);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun cancel_rejects_a_delisted_owner() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    env.allow(&mut vault, ALICE, 0);
    pas_entry::cancel_withdrawal(&mut vault, &env.registry, request, &account, env.scenario.ctx());
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::EWrongAccount)]
fun cancel_rejects_another_owners_account() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    let other = account::create(&mut env.namespace, PAYOUT);
    pas_entry::cancel_withdrawal(&mut vault, &env.registry, request, &other, env.scenario.ctx());
    destroy(other);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotRequestOwner)]
fun cancel_rejects_another_sender() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, BOB, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    ts::return_shared(account);
    env.scenario.next_tx(BOB);
    let account = env
        .scenario
        .take_shared_by_id<Account>(env.namespace.account_address(ALICE).to_id());
    pas_entry::cancel_withdrawal(&mut vault, &env.registry, request, &account, env.scenario.ctx());
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

/// The account of the object with `uid`, funded with 1,000 shares, and the object's request of
/// 300 of them in request 1, paid out to PAYOUT. The next sender is ALICE.
fun object_request(
    env: &mut Env,
    vault: &mut Vault<TEST_ASSET, TEST_SHARE>,
    policy: &Policy<Balance<TEST_SHARE>>,
    uid: &mut UID,
): (Account, WithdrawalRequest<TEST_SHARE>) {
    let owner = uid.to_address();
    env.attach_queue(vault);
    env.allow(vault, ALICE, 10_000);
    env.allow(vault, owner, 10_000);
    env.allow(vault, PAYOUT, 10_000);
    let mut account = env.fund(vault, owner, 1_000);
    let auth = account::new_auth_as_object(uid);
    let unlocked = account.unlock_balance<TEST_SHARE>(&auth, 300, env.scenario.ctx());
    let request = pas_entry::request_withdrawal(
        vault,
        &env.registry,
        policy,
        unlocked,
        1,
        PAYOUT,
        option::none(),
        &env.clock,
    );
    (account, request)
}

#[test]
fun cancel_as_object_returns_shares_to_the_object_account() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let mut uid = object::new(env.scenario.ctx());
    let (account, request) = env.object_request(&mut vault, &policy, &mut uid);
    pas_entry::cancel_withdrawal_as_object(&mut vault, &env.registry, request, &account, &mut uid);
    assert_eq!(vault.pending_shares(), 0);
    ts::return_shared(account);
    env.scenario.next_tx(ALICE);
    let mut account = env
        .scenario
        .take_shared_by_id<Account>(env.namespace.account_address(uid.to_address()).to_id());
    let auth = account::new_auth_as_object(&mut uid);
    let unlocked = account.unlock_balance<TEST_SHARE>(&auth, 1_000, env.scenario.ctx());
    let again = pas_entry::request_withdrawal(
        &mut vault,
        &env.registry,
        &policy,
        unlocked,
        2,
        PAYOUT,
        option::none(),
        &env.clock,
    );
    assert_eq!(vault.pending_shares(), 1_000);
    destroy(again);
    uid.delete();
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

/// Neither a pause nor the request's expiry stops the cancellation.
#[test]
fun cancel_as_object_runs_while_paused_and_after_expiry() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let mut uid = object::new(env.scenario.ctx());
    let (account, request) = env.object_request(&mut vault, &policy, &mut uid);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.pause(&env.registry, &auth);
    env.clock.set_for_testing(START_MS + 30 * MS_PER_DAY);
    pas_entry::cancel_withdrawal_as_object(&mut vault, &env.registry, request, &account, &mut uid);
    assert_eq!(vault.pending_shares(), 0);
    uid.delete();
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotRequestOwner)]
fun cancel_as_object_rejects_another_object() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let mut uid = object::new(env.scenario.ctx());
    let (account, request) = env.object_request(&mut vault, &policy, &mut uid);
    let mut other = object::new(env.scenario.ctx());
    pas_entry::cancel_withdrawal_as_object(
        &mut vault,
        &env.registry,
        request,
        &account,
        &mut other,
    );
    other.delete();
    uid.delete();
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun cancel_as_object_rejects_a_delisted_object() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let mut uid = object::new(env.scenario.ctx());
    let (account, request) = env.object_request(&mut vault, &policy, &mut uid);
    env.allow(&mut vault, uid.to_address(), 0);
    pas_entry::cancel_withdrawal_as_object(&mut vault, &env.registry, request, &account, &mut uid);
    uid.delete();
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun finalize_lowers_the_owner_deposited() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    let request_id = object::id(&request);
    env.pass_cooldown();
    vault.finalize_withdrawal(&env.registry, request, &env.clock, env.scenario.ctx());
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 10_000);
    assert_eq!(deposited, 700);
    let (_, payout_deposited) = pas_entry::allocation(&vault, PAYOUT);
    assert_eq!(payout_deposited, 0);
    assert_eq!(
        event::events_by_type<WithdrawalFinalized<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_finalized_for_testing(
                object::id(&vault),
                request_id,
                ALICE,
                PAYOUT,
                300,
                300,
                700,
                700,
            ),
        ],
    );
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun finalize_rejects_a_delisted_payout() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    env.allow(&mut vault, PAYOUT, 0);
    env.pass_cooldown();
    vault.finalize_withdrawal(&env.registry, request, &env.clock, env.scenario.ctx());
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun finalize_rejects_a_delisted_owner() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    env.allow(&mut vault, ALICE, 0);
    env.pass_cooldown();
    vault.finalize_withdrawal(&env.registry, request, &env.clock, env.scenario.ctx());
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

// === Transfers ===

/// A new shared account of `owner`, taken again in the next transaction of the current sender.
fun open_account(env: &mut Env, owner: address): Account {
    account::create_and_share(&mut env.namespace, owner);
    let sender = env.scenario.ctx().sender();
    env.scenario.next_tx(sender);
    env.scenario.take_shared_by_id<Account>(env.namespace.account_address(owner).to_id())
}

/// The sender sends `amount` shares from `from` to `to`, approved by the vault.
fun send(
    env: &mut Env,
    vault: &Vault<TEST_ASSET, TEST_SHARE>,
    policy: &Policy<Balance<TEST_SHARE>>,
    from: &mut Account,
    to: &Account,
    amount: u64,
) {
    let auth = account::new_auth(env.scenario.ctx());
    let mut request = from.send_balance<TEST_SHARE>(&auth, to, amount, env.scenario.ctx());
    pas_entry::approve_transfer(vault, &env.registry, &mut request);
    send_funds::resolve_balance(request, policy);
}

#[test]
fun approve_transfer_moves_shares_between_listed_holders() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, BOB, 10_000);
    let mut from = env.fund(&mut vault, ALICE, 1_000);
    let to = env.open_account(BOB);
    env.send(&vault, &policy, &mut from, &to, 300);
    ts::return_shared(from);
    ts::return_shared(to);
    env.scenario.next_tx(BOB);
    let mut to = env
        .scenario
        .take_shared_by_id<Account>(env.namespace.account_address(BOB).to_id());
    let unlocked = env.unlock(&mut to, 300);
    let assets = env.redeem(&mut vault, &policy, unlocked);
    assert_eq!(assets.value(), 300);
    assert_eq!(vault.total_supply(), 700);
    let (_, alice) = pas_entry::allocation(&vault, ALICE);
    let (_, bob) = pas_entry::allocation(&vault, BOB);
    assert_eq!(alice, 1_000);
    assert_eq!(bob, 0);
    destroy(assets);
    ts::return_shared(to);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun approve_transfer_rejects_an_unlisted_recipient() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let mut from = env.fund(&mut vault, ALICE, 1_000);
    let to = env.open_account(BOB);
    env.send(&vault, &policy, &mut from, &to, 300);
    ts::return_shared(from);
    ts::return_shared(to);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = vault::ENotListed)]
fun approve_transfer_rejects_an_unlisted_sender() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, BOB, 10_000);
    let mut from = env.fund(&mut vault, ALICE, 1_000);
    let to = env.open_account(BOB);
    env.allow(&mut vault, ALICE, 0);
    env.send(&vault, &policy, &mut from, &to, 300);
    ts::return_shared(from);
    ts::return_shared(to);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun approve_transfer_runs_while_paused() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, BOB, 10_000);
    let mut from = env.fund(&mut vault, ALICE, 1_000);
    let to = env.open_account(BOB);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.pause(&env.registry, &auth);
    env.scenario.next_tx(ALICE);
    assert_eq!(vault.paused(), true);
    env.send(&vault, &policy, &mut from, &to, 300);
    ts::return_shared(from);
    ts::return_shared(to);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun approve_transfer_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, BOB, 10_000);
    let mut from = env.fund(&mut vault, ALICE, 1_000);
    let to = env.open_account(BOB);
    env.retire_current_version();
    env.send(&vault, &policy, &mut from, &to, 300);
    ts::return_shared(from);
    ts::return_shared(to);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun approve_transfer_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let vault = env.create_coin_vault(treasury, metadata);
    env.scenario.next_tx(ALICE);
    let mut from = env.open_account(ALICE);
    let to = env.open_account(BOB);
    let auth = account::new_auth(env.scenario.ctx());
    let mut request = from.send_balance<TEST_SHARE>(&auth, &to, 0, env.scenario.ctx());
    pas_entry::approve_transfer(&vault, &env.registry, &mut request);
    destroy(request);
    ts::return_shared(from);
    ts::return_shared(to);
    destroy(vault);
    env.teardown();
}

// === Seizure ===

/// ALICE holds 1_000 shares; OWNER has an account. Returns ALICE's account and OWNER's account,
/// with OWNER as the next sender.
fun seizure_setup(env: &mut Env, vault: &mut Vault<TEST_ASSET, TEST_SHARE>): (Account, Account) {
    env.allow(vault, ALICE, 10_000);
    let alice = env.fund(vault, ALICE, 1_000);
    let owner = env.open_account(OWNER);
    env.scenario.next_tx(OWNER);
    (alice, owner)
}

#[test]
fun clawback_moves_shares_to_the_owner_account() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let (mut alice, owner) = env.seizure_setup(&mut vault);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    let request = alice.clawback_balance<TEST_SHARE>(400, env.scenario.ctx());
    pas_entry::clawback(&vault, &env.registry, &auth, &policy, request, &owner);
    assert_eq!(
        event::events_by_type<SharesSeized<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::shares_seized_for_testing(
                object::id(&vault),
                ALICE,
                OWNER,
                400,
                option::none(),
            ),
        ],
    );
    assert_eq!(vault.total_supply(), 1_000);
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 10_000);
    assert_eq!(deposited, 1_000);
    ts::return_shared(alice);
    ts::return_shared(owner);
    env.allow(&mut vault, OWNER, 10_000);
    env.scenario.next_tx(OWNER);
    let mut owner = env
        .scenario
        .take_shared_by_id<Account>(env.namespace.account_address(OWNER).to_id());
    let unlocked = env.unlock(&mut owner, 400);
    let assets = env.redeem(&mut vault, &policy, unlocked);
    assert_eq!(assets.value(), 400);
    destroy(assets);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::EWrongAccount)]
fun clawback_to_another_account_aborts() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let (mut alice, owner) = env.seizure_setup(&mut vault);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    let request = alice.clawback_balance<TEST_SHARE>(400, env.scenario.ctx());
    pas_entry::clawback(&vault, &env.registry, &auth, &policy, request, &alice);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun seize_request_cancels_and_moves_escrow() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut alice = env.fund(&mut vault, ALICE, 1_000);
    let owner = env.open_account(OWNER);
    let request = env.request(&mut vault, &policy, &mut alice, 300);
    let request_id = object::id(&request);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::seize_request(&mut vault, &env.registry, &auth, request, &owner);
    assert_eq!(vault.pending_shares(), 0);
    assert_eq!(
        event::events_by_type<WithdrawalCancelled<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::withdrawal_cancelled_for_testing(
                object::id(&vault),
                request_id,
                ALICE,
                300,
                1_000,
                1_000,
            ),
        ],
    );
    assert_eq!(
        event::events_by_type<SharesSeized<TEST_ASSET, TEST_SHARE>>(),
        vector[
            events::shares_seized_for_testing(
                object::id(&vault),
                ALICE,
                OWNER,
                300,
                option::some(request_id),
            ),
        ],
    );
    let (bps, deposited) = pas_entry::allocation(&vault, ALICE);
    assert_eq!(bps, 10_000);
    assert_eq!(deposited, 1_000);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun seize_request_works_for_a_delisted_owner() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut alice = env.fund(&mut vault, ALICE, 1_000);
    let owner = env.open_account(OWNER);
    let request = env.request(&mut vault, &policy, &mut alice, 300);
    env.allow(&mut vault, ALICE, 0);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::seize_request(&mut vault, &env.registry, &auth, request, &owner);
    assert_eq!(vault.pending_shares(), 0);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test]
fun seize_an_expired_request() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut alice = env.fund(&mut vault, ALICE, 1_000);
    let owner = env.open_account(OWNER);
    let request = env.request(&mut vault, &policy, &mut alice, 300);
    env.clock.set_for_testing(START_MS + 1000 * MS_PER_DAY);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::seize_request(&mut vault, &env.registry, &auth, request, &owner);
    assert_eq!(vault.pending_shares(), 0);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::EWrongAccount)]
fun seize_request_to_another_account_aborts() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut alice = env.fund(&mut vault, ALICE, 1_000);
    let owner = env.open_account(OWNER);
    let request = env.request(&mut vault, &policy, &mut alice, 300);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::seize_request(&mut vault, &env.registry, &auth, request, &alice);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun seize_request_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let mut vault = env.create_coin_vault(treasury, metadata);
    env.scenario.next_tx(OWNER);
    let owner = env.open_account(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.attach_withdrawal_queue(&env.registry, &auth);
    let request = vault.request_withdrawal(
        &env.registry,
        balance::create_for_testing<TEST_SHARE>(1),
        ALICE,
        1,
        ALICE,
        option::none(),
        &env.clock,
    );
    pas_entry::seize_request(&mut vault, &env.registry, &auth, request, &owner);
    ts::return_shared(owner);
    destroy(vault);
    env.teardown();
}

// === Every PAS entry checks the version and the vault kind ===

/// A Policy for the share currency made outside any vault, as the creator of a Coin vault could
/// have made one before handing the TreasuryCap to the vault.
fun outside_policy(env: &mut Env): Policy<Balance<TEST_SHARE>> {
    let mut other_treasury = coin::create_treasury_cap_for_testing<TEST_SHARE>(env.scenario.ctx());
    let (policy, policy_cap) = policy::new_for_currency(
        &mut env.namespace,
        &mut other_treasury,
        true,
    );
    destroy(policy_cap);
    destroy(other_treasury);
    policy
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun set_allowed_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    env.retire_current_version();
    pas_entry::set_allowed(&mut vault, &env.registry, &auth, ALICE, 10_000);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun set_deposited_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    env.retire_current_version();
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 100);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun deposit_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let account = account::create(&mut env.namespace, ALICE);
    env.retire_current_version();
    env.pas_deposit(&mut vault, &account, 1_000);
    destroy(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun redeem_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.allow(&mut vault, ALICE, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let unlocked = env.unlock(&mut account, 400);
    env.retire_current_version();
    let assets = env.redeem(&mut vault, &policy, unlocked);
    destroy(assets);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun request_withdrawal_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    env.retire_current_version();
    let request = env.request(&mut vault, &policy, &mut account, 300);
    destroy(request);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun cancel_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut account = env.fund(&mut vault, ALICE, 1_000);
    let request = env.request(&mut vault, &policy, &mut account, 300);
    env.retire_current_version();
    pas_entry::cancel_withdrawal(&mut vault, &env.registry, request, &account, env.scenario.ctx());
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun clawback_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    let (mut alice, owner) = env.seizure_setup(&mut vault);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    let request = alice.clawback_balance<TEST_SHARE>(400, env.scenario.ctx());
    env.retire_current_version();
    pas_entry::clawback(&vault, &env.registry, &auth, &policy, request, &owner);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = versioning::EVersionRetired)]
fun seize_request_aborts_for_a_retired_version() {
    let (mut env, mut vault, policy) = setup_pas_vault(config());
    env.attach_queue(&mut vault);
    env.allow(&mut vault, ALICE, 10_000);
    env.allow(&mut vault, PAYOUT, 10_000);
    let mut alice = env.fund(&mut vault, ALICE, 1_000);
    let owner = env.open_account(OWNER);
    let request = env.request(&mut vault, &policy, &mut alice, 300);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    env.retire_current_version();
    pas_entry::seize_request(&mut vault, &env.registry, &auth, request, &owner);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun set_allowed_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let mut vault = env.create_coin_vault(treasury, metadata);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_allowed(&mut vault, &env.registry, &auth, ALICE, 10_000);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun set_deposited_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let mut vault = env.create_coin_vault(treasury, metadata);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    pas_entry::set_deposited(&mut vault, &env.registry, &auth, ALICE, 100);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun redeem_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let mut vault = env.create_coin_vault(treasury, metadata);
    let policy = env.outside_policy();
    env.scenario.next_tx(ALICE);
    let mut account = env.open_account(ALICE);
    let unlocked = env.unlock(&mut account, 0);
    let assets = env.redeem(&mut vault, &policy, unlocked);
    destroy(assets);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun request_withdrawal_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let mut vault = env.create_coin_vault(treasury, metadata);
    let policy = env.outside_policy();
    env.scenario.next_tx(ALICE);
    let mut account = env.open_account(ALICE);
    let request = env.request(&mut vault, &policy, &mut account, 0);
    destroy(request);
    ts::return_shared(account);
    destroy(vault);
    destroy(policy);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun cancel_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let mut vault = env.create_coin_vault(treasury, metadata);
    env.scenario.next_tx(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    vault.attach_withdrawal_queue(&env.registry, &auth);
    let request = vault.request_withdrawal(
        &env.registry,
        balance::create_for_testing<TEST_SHARE>(1),
        ALICE,
        1,
        ALICE,
        option::none(),
        &env.clock,
    );
    env.scenario.next_tx(ALICE);
    let account = env.open_account(ALICE);
    pas_entry::cancel_withdrawal(&mut vault, &env.registry, request, &account, env.scenario.ctx());
    ts::return_shared(account);
    destroy(vault);
    env.teardown();
}

#[test, expected_failure(abort_code = pas_entry::ENotPasVault)]
fun clawback_rejects_a_coin_vault() {
    let (mut env, treasury, metadata) = setup();
    let vault = env.create_coin_vault(treasury, metadata);
    let policy = env.outside_policy();
    env.scenario.next_tx(OWNER);
    let mut alice = env.open_account(ALICE);
    let owner = env.open_account(OWNER);
    let auth = vault.auth<_, _, OwnerRole>(&env.registry, env.scenario.ctx());
    let request = alice.clawback_balance<TEST_SHARE>(0, env.scenario.ctx());
    pas_entry::clawback(&vault, &env.registry, &auth, &policy, request, &owner);
    ts::return_shared(alice);
    ts::return_shared(owner);
    destroy(vault);
    destroy(policy);
    env.teardown();
}
