#[test_only]
module upshift_vault::versioning_tests;

use std::unit_test::{assert_eq, destroy};
use upshift_vault::versioning;

#[test]
fun block_and_unblock_preserve_other_versions() {
    let mut state = versioning::new();
    let current = versioning::breaking_version!();
    assert_eq!(current, 1);
    assert_eq!(state.blocked_versions().length(), 0);
    state.assert_valid_version();

    assert!(state.block_version(current + 1));
    assert!(!state.block_version(current + 1));
    assert_eq!(state.blocked_versions().length(), 1);
    assert!(!state.is_valid_version(current + 1));
    state.assert_valid_version();

    state.block_version(current);
    assert!(!state.is_valid_version(current));
    assert!(state.unblock_version(current));
    assert!(!state.unblock_version(current));
    state.assert_valid_version();
    assert!(!state.is_valid_version(current + 1));
    state.unblock_version(current + 1);
    assert_eq!(state.blocked_versions().length(), 0);
    destroy(state);
}

#[test, expected_failure(abort_code = versioning::EVersionBlocked, location = versioning)]
fun blocked_current_version_aborts() {
    let mut state = versioning::new();
    state.block_version(versioning::breaking_version!());
    state.assert_valid_version();
    abort
}
