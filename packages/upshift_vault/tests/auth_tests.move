#[test_only]
module upshift_vault::auth_tests;

use std::unit_test::{assert_eq, destroy};
use upshift_vault::{auth, roles::{Self, OwnerRole, OperatorRole}};

public struct ShareScope has drop {}

#[test]
fun authorization_records_holder_and_keeps_issuance_snapshot() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.grant<OperatorRole>(@0xB);
    let authorization = auth::new<ShareScope, OperatorRole>(&state, @0xB);
    assert_eq!(authorization.addr(), @0xB);
    state.revoke<OperatorRole>(@0xB);
    assert!(!state.has_role<OperatorRole>(@0xB));
    assert_eq!(authorization.addr(), @0xB);
    destroy(state);
}

#[test]
fun handover_changes_who_can_issue_owner_authorization() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    let before = auth::new<ShareScope, OwnerRole>(&state, @0xA);
    assert_eq!(before.addr(), @0xA);
    state.nominate_owner(@0xB, 0);
    state.accept_owner(@0xB, 1);
    let after = auth::new<ShareScope, OwnerRole>(&state, @0xB);
    assert_eq!(after.addr(), @0xB);
    destroy(state);
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun unregistered_sender_cannot_issue_authorization() {
    let state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    auth::new<ShareScope, OperatorRole>(&state, @0xB);
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun owner_does_not_implicitly_hold_operator_role() {
    let state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    auth::new<ShareScope, OperatorRole>(&state, @0xA);
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun revoked_holder_cannot_issue_new_authorization() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.grant<OperatorRole>(@0xB);
    state.revoke<OperatorRole>(@0xB);
    auth::new<ShareScope, OperatorRole>(&state, @0xB);
    abort
}

#[test, expected_failure(abort_code = auth::ENotAuthorized, location = auth)]
fun previous_owner_cannot_issue_authorization_after_handover() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    state.accept_owner(@0xB, 1);
    auth::new<ShareScope, OwnerRole>(&state, @0xA);
    abort
}
