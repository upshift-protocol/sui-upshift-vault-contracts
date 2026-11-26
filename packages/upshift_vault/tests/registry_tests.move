#[test_only]
module upshift_vault::registry_tests;

use std::{type_name, unit_test::assert_eq};
use sui::{event, test_scenario::{Self as ts, Scenario}};
use upshift_vault::{
    auth,
    events::{
        Self,
        RoleGranted,
        RoleRevoked,
        MinVersionRaised,
        ProtocolAdminProposed,
        ProtocolAdminProposalCancelled,
    },
    registry::{Self, Registry},
    roles::{Self, ProtocolAdminRole, VaultCreatorRole, OwnerRole, OperatorRole},
    versioning
};

fun setup(): Scenario {
    let mut scenario = ts::begin(@0xA);
    registry::init_for_testing(scenario.ctx());
    scenario.next_tx(@0xA);
    scenario
}

/// The sender proposes `addr`, which accepts in its own transaction; the sender sends the next.
fun add_admin(scenario: &mut Scenario, addr: address) {
    let sender = scenario.ctx().sender();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, addr);
    ts::return_shared(registry);
    scenario.next_tx(addr);
    let mut registry = scenario.take_shared<Registry>();
    registry.accept_protocol_admin(scenario.ctx());
    ts::return_shared(registry);
    scenario.next_tx(sender);
}

/// Simulate a later package having retired this one.
fun retire_current_version(registry: &mut Registry) {
    registry.set_min_version_for_testing(versioning::breaking_version!() + 1);
}

#[test]
fun publication_grants_only_protocol_admin_and_shares_registry() {
    let mut scenario = ts::begin(@0xA);
    registry::init_for_testing(scenario.ctx());
    let granted = event::events_by_type<RoleGranted>();
    scenario.next_tx(@0xA);
    let registry = scenario.take_shared<Registry>();
    assert_eq!(
        granted,
        vector[
            events::role_granted_for_testing(
                object::id(&registry),
                type_name::with_original_ids<ProtocolAdminRole>(),
                @0xA,
            ),
        ],
    );
    assert!(registry.roles().has_role<ProtocolAdminRole>(@0xA));
    assert!(!registry.roles().has_role<VaultCreatorRole>(@0xA));
    assert!(!registry.roles().has_role<OwnerRole>(@0xA));
    assert!(!registry.roles().has_role<OperatorRole>(@0xA));
    assert_eq!(registry.roles().owner(), option::none());
    assert_eq!(registry.protocol_admin_count(), 1);
    assert_eq!(registry.min_version(), versioning::breaking_version!());
    assert_eq!(registry.auth<ProtocolAdminRole>(scenario.ctx()).addr(), @0xA);
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun typed_roles_and_admin_count_change_only_on_membership_changes() {
    let mut scenario = setup();
    add_admin(&mut scenario, @0xB);
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    // Proposing a current administrator changes nothing.
    registry.propose_protocol_admin(&authorization, @0xB);
    assert!(!registry.is_pending_protocol_admin(@0xB));
    registry.grant_vault_creator(&authorization, @0xB);
    assert_eq!(event::events_by_type<RoleGranted>().length(), 1);
    registry.grant_vault_creator(&authorization, @0xB);
    assert_eq!(registry.protocol_admin_count(), 2);
    assert!(registry.roles().has_role<ProtocolAdminRole>(@0xB));
    assert!(registry.roles().has_role<VaultCreatorRole>(@0xB));
    assert_eq!(event::events_by_type<RoleGranted>().length(), 1);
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
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun revoked_admin_authorization_keeps_its_transaction_snapshot() {
    let mut scenario = setup();
    add_admin(&mut scenario, @0xB);
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.revoke_protocol_admin(&authorization, @0xA);
    assert!(!registry.roles().has_role<ProtocolAdminRole>(@0xA));
    registry.grant_vault_creator(&authorization, @0xC);
    assert!(registry.roles().has_role<VaultCreatorRole>(@0xC));
    assert_eq!(registry.protocol_admin_count(), 1);
    ts::return_shared(registry);
    scenario.next_tx(@0xB);
    add_admin(&mut scenario, @0xC);
    let registry = scenario.take_shared<Registry>();
    assert_eq!(registry.protocol_admin_count(), 2);
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun a_proposed_admin_holds_and_counts_only_after_accepting() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    registry.propose_protocol_admin(&authorization, @0xB);
    assert_eq!(
        event::events_by_type<ProtocolAdminProposed>(),
        vector[events::protocol_admin_proposed_for_testing(object::id(&registry), @0xB)],
    );
    assert!(registry.is_pending_protocol_admin(@0xB));
    assert!(!registry.roles().has_role<ProtocolAdminRole>(@0xB));
    assert_eq!(registry.protocol_admin_count(), 1);
    assert_eq!(event::events_by_type<RoleGranted>().length(), 0);
    ts::return_shared(registry);

    scenario.next_tx(@0xB);
    let mut registry = scenario.take_shared<Registry>();
    registry.accept_protocol_admin(scenario.ctx());
    assert_eq!(
        event::events_by_type<RoleGranted>(),
        vector[
            events::role_granted_for_testing(
                object::id(&registry),
                type_name::with_original_ids<ProtocolAdminRole>(),
                @0xB,
            ),
        ],
    );
    assert!(!registry.is_pending_protocol_admin(@0xB));
    assert!(registry.roles().has_role<ProtocolAdminRole>(@0xB));
    assert_eq!(registry.protocol_admin_count(), 2);
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun a_cancelled_proposal_cannot_be_accepted_and_is_idempotent() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    registry.cancel_protocol_admin_proposal(&authorization, @0xB);
    registry.cancel_protocol_admin_proposal(&authorization, @0xB);
    assert_eq!(
        event::events_by_type<ProtocolAdminProposalCancelled>(),
        vector[events::protocol_admin_proposal_cancelled_for_testing(object::id(&registry), @0xB)],
    );
    assert!(!registry.is_pending_protocol_admin(@0xB));
    assert_eq!(registry.protocol_admin_count(), 1);
    ts::return_shared(registry);
    scenario.end();
}

#[test, expected_failure(abort_code = registry::ENotProposed, location = registry)]
fun an_address_that_was_not_proposed_cannot_accept() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    ts::return_shared(registry);
    scenario.next_tx(@0xC);
    scenario.take_shared<Registry>().accept_protocol_admin(scenario.ctx());
    abort
}

/// The last-admin guard counts only accepted administrators: a pending proposal, such as one
/// to a mistyped address, does not let the only administrator revoke itself.
#[test, expected_failure(abort_code = registry::ELastProtocolAdmin, location = registry)]
fun a_pending_proposal_does_not_count_toward_the_last_admin_guard() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xA);
    abort
}

#[test]
fun anyone_can_retire_older_versions_without_duplicate_events() {
    let mut scenario = setup();
    scenario.next_tx(@0xB);
    let mut registry = scenario.take_shared<Registry>();
    let current = versioning::breaking_version!();
    registry.set_min_version_for_testing(current - 1);
    registry.retire_older_versions();
    registry.retire_older_versions();
    assert_eq!(registry.min_version(), current);
    registry.assert_valid_version();
    assert_eq!(event::events_by_type<MinVersionRaised>().length(), 1);
    assert_eq!(registry.protocol_admin_count(), 1);
    assert!(!registry.roles().has_role<ProtocolAdminRole>(@0xB));
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun retiring_at_the_current_minimum_changes_nothing() {
    let scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    registry.retire_older_versions();
    assert_eq!(registry.min_version(), versioning::breaking_version!());
    assert_eq!(event::events_by_type<MinVersionRaised>().length(), 0);
    ts::return_shared(registry);
    scenario.end();
}

#[test]
fun retired_version_keeps_reads_available() {
    let scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    retire_current_version(&mut registry);
    assert_eq!(registry.min_version(), versioning::breaking_version!() + 1);
    assert_eq!(registry.protocol_admin_count(), 1);
    assert!(registry.roles().has_role<ProtocolAdminRole>(@0xA));
    ts::return_shared(registry);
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
    ts::return_shared(registry);
    scenario.next_tx(@0xB);
    scenario.take_shared<Registry>().auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun revoked_admin_cannot_issue_another_authorization() {
    let mut scenario = setup();
    add_admin(&mut scenario, @0xB);
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.revoke_protocol_admin(&authorization, @0xA);
    registry.auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun a_proposed_admin_cannot_issue_authorization_before_accepting() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    ts::return_shared(registry);
    scenario.next_tx(@0xB);
    scenario.take_shared<Registry>().auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = registry::ELastProtocolAdmin, location = registry)]
fun last_admin_cannot_be_revoked_after_idempotent_updates() {
    let mut scenario = setup();
    add_admin(&mut scenario, @0xB);
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xB);
    registry.revoke_protocol_admin(&authorization, @0xA);
    abort
}

#[test, expected_failure(abort_code = registry::EZeroAddress, location = registry)]
fun zero_protocol_admin_is_rejected() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0x0);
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

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_retire_older_versions() {
    let scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    retire_current_version(&mut registry);
    registry.retire_older_versions();
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_issue_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    retire_current_version(&mut registry);
    registry.auth<ProtocolAdminRole>(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_propose_admin_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    retire_current_version(&mut registry);
    registry.propose_protocol_admin(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_cancel_admin_proposal_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    retire_current_version(&mut registry);
    registry.cancel_protocol_admin_proposal(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_accept_admin() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.propose_protocol_admin(&authorization, @0xB);
    retire_current_version(&mut registry);
    ts::return_shared(registry);
    scenario.next_tx(@0xB);
    scenario.take_shared<Registry>().accept_protocol_admin(scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_revoke_admin_with_existing_authorization() {
    let mut scenario = setup();
    add_admin(&mut scenario, @0xB);
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    retire_current_version(&mut registry);
    registry.revoke_protocol_admin(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_grant_creator_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    retire_current_version(&mut registry);
    registry.grant_vault_creator(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_revoke_creator_with_existing_authorization() {
    let mut scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    let authorization = registry.auth<ProtocolAdminRole>(scenario.ctx());
    registry.grant_vault_creator(&authorization, @0xB);
    retire_current_version(&mut registry);
    registry.revoke_vault_creator(&authorization, @0xB);
    abort
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_cannot_borrow_uid_for_vault_creation() {
    let scenario = setup();
    let mut registry = scenario.take_shared<Registry>();
    retire_current_version(&mut registry);
    registry.uid_mut();
    abort
}
