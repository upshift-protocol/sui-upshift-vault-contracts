/// Defines compatibility-version state stored inside the protocol Registry.
/// Provides package-only version checks and retirement of earlier versions.
module upshift_vault::versioning;

#[error(code = 0)]
const EVersionRetired: vector<u8> = b"Package compatibility version is retired";

/// Registry-owned minimum version shared by all vaults and withdrawal requests.
/// It only increases, so a retired version never becomes valid again.
public struct Versioning has store {
    min_version: u64,
}

/// Start at this package's compatibility version; the original package retires nothing.
public(package) fun new(): Versioning {
    Versioning { min_version: breaking_version!() }
}

/// Expand the package compatibility marker at the call site.
/// Once an upgrade with a higher marker is published, anyone can retire all earlier code,
/// so increment it only when earlier code must stop running.
public macro fun breaking_version(): u64 {
    1
}

/// Return whether the supplied compatibility version is at or above the minimum.
public(package) fun is_valid_version(versioning: &Versioning, version: u64): bool {
    version >= versioning.min_version
}

/// Aborts if this package's compatibility version has been retired.
public(package) fun assert_valid_version(versioning: &Versioning) {
    assert!(versioning.is_valid_version(breaking_version!()), EVersionRetired);
}

public(package) fun min_version(versioning: &Versioning): u64 {
    versioning.min_version
}

/// Raise the minimum to this package's compatibility version, retiring every earlier one.
/// Takes no version argument: a caller can retire neither the package it calls nor a later one.
/// Returns whether the minimum changed.
public(package) fun retire_older_versions(versioning: &mut Versioning): bool {
    let version = breaking_version!();
    let raised = version > versioning.min_version;
    if (raised) {
        versioning.min_version = version;
    };
    raised
}

#[test_only]
public fun set_min_version_for_testing(versioning: &mut Versioning, min_version: u64) {
    versioning.min_version = min_version;
}
