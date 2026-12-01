#[test_only]
module upshift_vault::roles_tests;

use std::unit_test::{assert_eq, destroy};
use upshift_vault::roles::{
    Self,
    OwnerRole,
    OperatorRole,
    PauserRole,
    ProtocolAdminRole,
    VaultCreatorRole,
};

#[test]
fun typed_membership_is_independent_and_updates_are_idempotent() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    assert_eq!(state.owner(), option::some(@0xA));
    assert!(state.has_role<OwnerRole>(@0xA));
    assert!(!state.has_role<OperatorRole>(@0xA));

    assert!(state.grant<OperatorRole>(@0xA));
    assert!(state.grant<OperatorRole>(@0xB));
    assert!(!state.grant<OperatorRole>(@0xB));
    assert!(state.has_role<OperatorRole>(@0xB));
    assert!(!state.has_role<OwnerRole>(@0xB));
    assert!(!state.has_role<ProtocolAdminRole>(@0xB));
    assert!(!state.has_role<OperatorRole>(@0xC));

    assert!(state.revoke<OperatorRole>(@0xA));
    assert!(!state.revoke<OperatorRole>(@0xA));
    assert!(!state.revoke<OperatorRole>(@0xC));
    assert!(!state.has_role<OperatorRole>(@0xA));
    assert!(state.has_role<OwnerRole>(@0xA));
    assert!(state.has_role<OperatorRole>(@0xB));
    state.revoke<OperatorRole>(@0xB);
    destroy(state);
}

#[test]
fun only_owner_and_pauser_roles_can_pause() {
    assert!(roles::can_pause<OwnerRole>());
    assert!(roles::can_pause<PauserRole>());
    assert!(!roles::can_pause<OperatorRole>());
    assert!(!roles::can_pause<ProtocolAdminRole>());
    assert!(!roles::can_pause<VaultCreatorRole>());
}

#[test]
fun protocol_roles_have_no_owner() {
    let mut state = roles::new(option::none(), &mut tx_context::dummy());
    state.grant<ProtocolAdminRole>(@0xA);
    state.grant<VaultCreatorRole>(@0xA);
    assert!(state.has_role<ProtocolAdminRole>(@0xA));
    assert!(state.has_role<VaultCreatorRole>(@0xA));
    assert!(!state.has_role<OwnerRole>(@0xA));
    assert_eq!(state.owner(), option::none());
    assert_eq!(state.pending_owner(), option::none());
    state.revoke<ProtocolAdminRole>(@0xA);
    assert!(state.has_role<VaultCreatorRole>(@0xA));
    state.revoke<VaultCreatorRole>(@0xA);
    destroy(state);
}

#[test]
fun handover_keeps_current_owner_until_acceptance_at_deadline() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.grant<OperatorRole>(@0xA);
    state.nominate_owner(@0xB, 1_000);
    let nomination = state.pending_owner().destroy_some();
    assert_eq!(nomination.nominee(), @0xB);
    assert_eq!(nomination.expires_at_ms(), 86_401_000);
    assert!(state.has_role<OwnerRole>(@0xA));
    assert!(!state.has_role<OwnerRole>(@0xB));

    state.accept_owner(@0xB, nomination.expires_at_ms());
    assert_eq!(state.owner(), option::some(@0xB));
    assert!(state.has_role<OwnerRole>(@0xB));
    assert!(!state.has_role<OwnerRole>(@0xA));
    assert!(state.has_role<OperatorRole>(@0xA));
    assert!(!state.has_role<OperatorRole>(@0xB));
    assert_eq!(state.pending_owner(), option::none());
    state.revoke<OperatorRole>(@0xA);
    destroy(state);
}

#[test]
fun replacement_nomination_restarts_deadline_without_changing_owner() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    state.nominate_owner(@0xC, 100);
    let nomination = state.pending_owner().destroy_some();
    assert_eq!(nomination.nominee(), @0xC);
    assert_eq!(nomination.expires_at_ms(), 86_400_100);
    assert_eq!(state.owner(), option::some(@0xA));
    state.accept_owner(@0xC, 101);
    assert_eq!(state.owner(), option::some(@0xC));
    destroy(state);
}

#[test]
fun expired_nomination_can_be_replaced() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    assert_eq!(state.owner(), option::some(@0xA));
    state.nominate_owner(@0xC, 86_400_001);
    state.accept_owner(@0xC, 86_400_002);
    assert_eq!(state.owner(), option::some(@0xC));
    destroy(state);
}

#[test]
fun cancelled_nomination_is_cleared_and_can_be_replaced() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    let cancelled = state.cancel_owner_nomination();
    assert_eq!(cancelled.nominee(), @0xB);
    assert_eq!(cancelled.expires_at_ms(), 86_400_000);
    assert_eq!(state.pending_owner(), option::none());
    assert_eq!(state.owner(), option::some(@0xA));
    state.nominate_owner(@0xC, 1);
    state.accept_owner(@0xC, 2);
    assert_eq!(state.owner(), option::some(@0xC));
    destroy(state);
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_initial_owner_aborts() {
    let _state = roles::new(option::some(@0x0), &mut tx_context::dummy());
    abort
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_role_holder_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.grant<OperatorRole>(@0x0);
    abort
}

#[test, expected_failure(abort_code = roles::EOwnerHandoverRequired, location = roles)]
fun granting_owner_directly_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.grant<OwnerRole>(@0xB);
    abort
}

#[test, expected_failure(abort_code = roles::EOwnerHandoverRequired, location = roles)]
fun revoking_owner_directly_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.revoke<OwnerRole>(@0xA);
    abort
}

#[test, expected_failure(abort_code = roles::ENoOwner, location = roles)]
fun nominating_owner_on_protocol_state_aborts() {
    let mut state = roles::new(option::none(), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    abort
}

#[test, expected_failure(abort_code = roles::ENoOwner, location = roles)]
fun accepting_owner_on_protocol_state_aborts() {
    let mut state = roles::new(option::none(), &mut tx_context::dummy());
    state.accept_owner(@0xB, 0);
    abort
}

#[test, expected_failure(abort_code = roles::EZeroAddress, location = roles)]
fun zero_nominee_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0x0, 0);
    abort
}

#[test, expected_failure(abort_code = roles::EAlreadyOwner, location = roles)]
fun nominating_current_owner_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xA, 0);
    abort
}

#[test, expected_failure(abort_code = roles::ENoNomination, location = roles)]
fun accepting_without_nomination_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.accept_owner(@0xB, 0);
    abort
}

#[test, expected_failure(abort_code = roles::ENoNomination, location = roles)]
fun cancelling_without_nomination_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.cancel_owner_nomination();
    abort
}

#[test, expected_failure(abort_code = roles::ENoNomination, location = roles)]
fun cancelled_nominee_cannot_accept() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    state.cancel_owner_nomination();
    state.accept_owner(@0xB, 1);
    abort
}

#[test, expected_failure(abort_code = roles::ENotNominee, location = roles)]
fun accepting_as_wrong_sender_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    state.accept_owner(@0xC, 1);
    abort
}

#[test, expected_failure(abort_code = roles::ENotNominee, location = roles)]
fun replaced_nominee_cannot_accept() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    state.nominate_owner(@0xC, 1);
    state.accept_owner(@0xB, 2);
    abort
}

#[test, expected_failure(abort_code = roles::ENominationExpired, location = roles)]
fun accepting_after_deadline_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, 0);
    state.accept_owner(@0xB, 86_400_001);
    abort
}

#[test]
fun nomination_at_the_last_time_whose_deadline_fits_is_accepted() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    let last = std::u64::max_value!() - 86_400_000;
    state.nominate_owner(@0xB, last);
    assert_eq!(state.pending_owner().destroy_some().expires_at_ms(), std::u64::max_value!());
    destroy(state);
}

#[test, expected_failure(abort_code = roles::EDeadlineOverflow, location = roles)]
fun nomination_one_millisecond_later_overflows() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, std::u64::max_value!() - 86_400_000 + 1);
    abort
}

#[test, expected_failure(abort_code = roles::EDeadlineOverflow, location = roles)]
fun overflowing_deadline_aborts() {
    let mut state = roles::new(option::some(@0xA), &mut tx_context::dummy());
    state.nominate_owner(@0xB, std::u64::max_value!());
    abort
}
