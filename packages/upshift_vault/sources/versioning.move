/// Defines compatibility-version state stored inside the protocol Registry.
/// Provides package-only version checks and block-list updates.
module upshift_vault::versioning;

use sui::vec_set::{Self, VecSet};

#[error(code = 0)]
const EVersionBlocked: vector<u8> = b"Package compatibility version is blocked";

/// Registry-owned block list shared by all vaults and withdrawal requests.
public struct Versioning has store {
    blocked_versions: VecSet<u64>,
}

/// Create an empty compatibility-version block list.
public(package) fun new(): Versioning {
    Versioning { blocked_versions: vec_set::empty() }
}

/// Expand the package compatibility marker at the call site.
/// Increment only when an upgrade must allow retiring earlier code.
public macro fun breaking_version(): u64 {
    1
}

/// Return whether the supplied compatibility version is absent from the block list.
public(package) fun is_valid_version(versioning: &Versioning, version: u64): bool {
    !versioning.blocked_versions.contains(&version)
}

/// Aborts if this package's compatibility version is blocked.
public(package) fun assert_valid_version(versioning: &Versioning) {
    assert!(versioning.is_valid_version(breaking_version!()), EVersionBlocked);
}

public(package) fun blocked_versions(versioning: &Versioning): &VecSet<u64> {
    &versioning.blocked_versions
}

/// Block a compatibility version after Registry authorization; duplicates are a no-op.
/// Returns whether the block list changed.
public(package) fun block_version(versioning: &mut Versioning, version: u64): bool {
    let blocked = versioning.is_valid_version(version);
    if (blocked) {
        versioning.blocked_versions.insert(version);
    };
    blocked
}

/// Unblock after Registry authorization, including while the current version is blocked.
/// An absent version is a no-op. Returns whether the block list changed.
public(package) fun unblock_version(versioning: &mut Versioning, version: u64): bool {
    let unblocked = !versioning.is_valid_version(version);
    if (unblocked) {
        versioning.blocked_versions.remove(&version);
    };
    unblocked
}
