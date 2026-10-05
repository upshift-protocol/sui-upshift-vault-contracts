/// Defines compatibility-version state stored inside the protocol Registry.
/// Provides package-only version checks and block-list updates.
#[allow(unused_field)]
module upshift_vault::versioning;

use sui::vec_set::VecSet;

/// Registry-owned block list shared by all vaults and withdrawal requests.
public struct Versioning has store {
    blocked_versions: VecSet<u64>,
}

/// Create an empty compatibility-version block list.
public(package) fun new(): Versioning {
    abort
}

/// Expand the package compatibility marker at the call site.
/// Increment only when an upgrade must allow retiring earlier code.
public macro fun breaking_version(): u64 {
    abort
}

/// Return whether the supplied compatibility version is absent from the block list.
public(package) fun is_valid_version(_versioning: &Versioning, _version: u64): bool {
    abort
}

/// Aborts if this package's compatibility version is blocked.
public(package) fun assert_valid_version(_versioning: &Versioning) {
    abort
}

public(package) fun blocked_versions(_versioning: &Versioning): &VecSet<u64> {
    abort
}

/// Block a compatibility version after Registry authorization.
public(package) fun block_version(_versioning: &mut Versioning, _version: u64) {
    abort
}

/// Unblock a compatibility version after Registry authorization.
public(package) fun unblock_version(_versioning: &mut Versioning, _version: u64) {
    abort
}
