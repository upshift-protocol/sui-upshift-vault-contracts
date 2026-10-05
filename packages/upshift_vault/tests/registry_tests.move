#[test_only]
module upshift_vault::registry_tests;

use std::{type_name, unit_test::{assert_eq, destroy}};
use sui::{event, package::{Self, UpgradeCap}, test_scenario::{Self, Scenario}};
use upshift_vault::{
    auth,
    events::{RoleGranted, RoleRevoked, VersionBlocked, VersionUnblocked, UpgradeCapBound},
    registry::{Self, Registry},
    roles::{Self, ProtocolAdminRole, VaultCreatorRole, OwnerRole, OperatorRole},
    versioning,
};

fun setup(): Scenario {
    let mut scenario = test_scenario::begin(@0xA);
    registry::init_for_testing(scenario.ctx());
    scenario.next_tx(@0xA);
    scenario
}

fun matching_cap(ctx: &mut TxContext): UpgradeCap {
    package::test_publish(type_name::original_id<Registry>().to_id(), ctx)
}

fun bind_cap_and_block_current_version(registry: &mut Registry, ctx: &mut TxContext) {
    let cap = matching_cap(ctx);
    registry.bind_upgrade_cap(&cap);
    registry.block_version(&cap, versioning::breaking_version!());
    destroy(cap);
}

#[test]
fun publication_grants_only_protocol_admin_and_shares_registry() {
    let mut scenario = test_scenario::begin(@0xA);
    registry::init_for_testing(scenario.ctx());
    assert_eq!(event::events_by_type<RoleGranted>().length(), 1);
    scenario.next_tx(@0xA);
    let registry = scenario.take_shared<Registry>();
    assert!(registry.roles().has_role<ProtocolAdminRole>(@0xA));
    assert!(!registry.roles().has_role<VaultCreatorRole>(@0xA));
    assert!(!registry.roles().has_role<OwnerRole>(@0xA));
    assert!(!registry.roles().has_role<OperatorRole>(@0xA));
    assert_eq!(registry.roles().owner(), option::none());
    assert_eq!(registry.protocol_admin_count(), 1);
    assert_eq!(registry.upgrade_cap_id(), option::none());
    assert_eq!(registry.blocked_versions().length(), 0);
    assert_eq!(registry.auth<ProtocolAdminRole>(scenario.ctx()).addr(), @0xA);
    test_scenario::return_shared(registry);
    scenario.end();
}

#[test]
fun typed_roles_and_admin_count_change_only_on_membership_changes() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0xB);
    registry.grant_protocol_admin(&authorization, @0xB);
    registry.grant_vault_creator(&authorization, @0xB);
    registry.grant_vault_creator(&authorization, @0xB);
    assert_eq!(registry.protocol_admin_count(), 2);
    assert!(registry.roles().has_role<ProtocolAdminRole>(@0xB));
    assert!(registry.roles().has_role<VaultCreatorRole>(@0xB));
    assert_eq!(event::events_by_type<RoleGranted>().length(), 2);
    registry.revoke_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0x0);
    assert_eq!(registry.protocol_admin_count(), 1);
    assert!(registry.roles().has_role<VaultCreatorRole>(@0xB));
    registry.revoke_vault_creator(&authorization, @0xB);
    registry.revoke_vault_creator(&authorization, @0xB);
    assert!(!registry.roles().has_role<ProtocolAdminRole>(@0xB));
    assert!(!registry.roles().has_role<VaultCreatorRole>(@0xB));
    assert_eq!(event::events_by_type<RoleRevoked>().length(), 2);
    test_scenario::return_shared(registry);
    scenario.end();
}

#[test]
fun revoked_admin_authorization_keeps_its_transaction_snapshot() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xA);
    assert!(!registry.roles().has_role<ProtocolAdminRole>(@0xA));
    registry.grant_vault_creator(&authorization, @0xC);
    assert!(registry.roles().has_role<VaultCreatorRole>(@0xC));
    assert_eq!(registry.protocol_admin_count(), 1);
    test_scenario::return_shared(registry);
    scenario.next_tx(@0xB);
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0xC);
    assert_eq!(registry.protocol_admin_count(), 2);
    test_scenario::return_shared(registry);
    scenario.end();
}

#[test]
fun bound_cap_can_recover_blocked_versions_without_duplicate_events() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let cap = matching_cap(scenario.ctx());
    let cap_id = object::id(&cap);
    registry.bind_upgrade_cap(&cap);
    assert_eq!(registry.upgrade_cap_id(), option::some(cap_id));
    let current = versioning::breaking_version!();
    registry.block_version(&cap, current);
    registry.block_version(&cap, current);
    registry.block_version(&cap, current + 1);
    assert_eq!(registry.blocked_versions().length(), 2);
    assert_eq!(registry.protocol_admin_count(), 1);
    assert!(registry.roles().has_role<ProtocolAdminRole>(@0xA));
    registry.unblock_version(&cap, current);
    registry.unblock_version(&cap, current);
    registry.assert_valid_version();
    assert_eq!(registry.blocked_versions().length(), 1);
    assert!(registry.blocked_versions().contains(&(current + 1)));
    assert_eq!(event::events_by_type<UpgradeCapBound>().length(), 1);
    assert_eq!(event::events_by_type<VersionBlocked>().length(), 2);
    assert_eq!(event::events_by_type<VersionUnblocked>().length(), 1);
    destroy(cap);
    test_scenario::return_shared(registry);
    scenario.end();
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun publisher_is_not_implicitly_a_vault_creator() {
    let mut scenario = setup();
    scenario.take_shared<Registry>().auth<VaultCreatorRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun shared_registry_does_not_authorize_an_unregistered_sender() {
    let mut scenario = setup();
    scenario.next_tx(@0xB);
    scenario.take_shared<Registry>().auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun vault_creation_permission_does_not_imply_protocol_admin() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_vault_creator(&authorization, @0xB);
    test_scenario::return_shared(registry);
    scenario.next_tx(@0xB);
    scenario.take_shared<Registry>().auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun revoked_admin_cannot_issue_another_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xA);
    registry.auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = registry::ELastProtocolAdmin, location = registry)]
fun last_admin_cannot_be_revoked_after_idempotent_updates() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0xB);
    registry.grant_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xA);
    abort
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_protocol_admin_is_rejected() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0x0);
    abort
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_vault_creator_is_rejected() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_vault_creator(&authorization, @0x0);
    abort
}

#[test, expected_failure(abort_code = registry::EWrongUpgradeCap, location = registry)]
fun another_packages_cap_cannot_be_bound() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let cap = package::test_publish(@0xBAD.to_id(), scenario.ctx());
    registry.bind_upgrade_cap(&cap);
    abort
}

#[test, expected_failure(abort_code = registry::EUpgradeCapAlreadyBound, location = registry)]
fun cap_binding_cannot_be_overwritten() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let cap = matching_cap(scenario.ctx());
    registry.bind_upgrade_cap(&cap);
    registry.bind_upgrade_cap(&cap);
    abort
}

#[test, expected_failure(abort_code = registry::EUpgradeCapNotBound, location = registry)]
fun an_unbound_cap_cannot_block_versions() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let cap = matching_cap(scenario.ctx());
    registry.block_version(&cap, 1);
    abort
}

#[test, expected_failure(abort_code = registry::EUpgradeCapNotBound, location = registry)]
fun an_unbound_cap_cannot_unblock_versions() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let cap = matching_cap(scenario.ctx());
    registry.unblock_version(&cap, 1);
    abort
}

#[test, expected_failure(abort_code = registry::EWrongUpgradeCap, location = registry)]
fun another_cap_for_the_same_package_cannot_manage_versions() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let cap = matching_cap(scenario.ctx());
    registry.bind_upgrade_cap(&cap);
    let other_cap = matching_cap(scenario.ctx());
    registry.block_version(&other_cap, 1);
    abort
}

#[test, expected_failure(abort_code = registry::EWrongUpgradeCap, location = registry)]
fun another_packages_cap_cannot_recover_a_blocked_version() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    bind_cap_and_block_current_version(&mut registry, scenario.ctx());
    let other_cap = package::test_publish(@0xBAD.to_id(), scenario.ctx());
    registry.unblock_version(&other_cap, versioning::breaking_version!());
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionBlocked, location = versioning)]
fun blocked_version_cannot_issue_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    bind_cap_and_block_current_version(&mut registry, scenario.ctx());
    registry.auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionBlocked, location = versioning)]
fun blocked_version_cannot_grant_admin_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    bind_cap_and_block_current_version(&mut registry, scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionBlocked, location = versioning)]
fun blocked_version_cannot_revoke_admin_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_protocol_admin(&authorization, @0xB);
    bind_cap_and_block_current_version(&mut registry, scenario.ctx());
    registry.revoke_protocol_admin(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionBlocked, location = versioning)]
fun blocked_version_cannot_grant_creator_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    bind_cap_and_block_current_version(&mut registry, scenario.ctx());
    registry.grant_vault_creator(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionBlocked, location = versioning)]
fun blocked_version_cannot_revoke_creator_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_vault_creator(&authorization, @0xB);
    bind_cap_and_block_current_version(&mut registry, scenario.ctx());
    registry.revoke_vault_creator(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionBlocked, location = versioning)]
fun blocked_version_cannot_borrow_uid_for_vault_creation() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    bind_cap_and_block_current_version(&mut registry, scenario.ctx());
    registry.uid_mut();
    abort
}
