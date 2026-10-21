#[test_only]
module upshift_vault::versioning_tests;

use std::unit_test::{assert_eq, destroy};
use upshift_vault::versioning;

#[test]
fun new_state_starts_at_this_package_version() {
    let state = versioning::new();
    let current = versioning::breaking_version!();
    assert_eq!(current, 2);
    assert_eq!(state.min_version(), current);
    assert!(state.is_valid_version(current));
    assert!(state.is_valid_version(current + 1));
    assert!(!state.is_valid_version(current - 1));
    state.assert_valid_version();
    destroy(state);
}

#[test]
fun retiring_raises_the_minimum_to_this_package_version_once() {
    let mut state = versioning::new();
    let current = versioning::breaking_version!();
    state.set_min_version_for_testing(current - 1);
    assert!(state.retire_older_versions());
    assert_eq!(state.min_version(), current);
    assert!(!state.retire_older_versions());
    assert_eq!(state.min_version(), current);
    state.assert_valid_version();
    destroy(state);
}

#[test]
fun retiring_never_lowers_the_minimum() {
    let mut state = versioning::new();
    let later = versioning::breaking_version!() + 1;
    state.set_min_version_for_testing(later);
    assert!(!state.retire_older_versions());
    assert_eq!(state.min_version(), later);
    destroy(state);
}

#[test, expected_failure(abort_code = versioning::EVersionRetired, location = versioning)]
fun retired_version_aborts() {
    let mut state = versioning::new();
    state.set_min_version_for_testing(versioning::breaking_version!() + 1);
    state.assert_valid_version();
    abort
}
