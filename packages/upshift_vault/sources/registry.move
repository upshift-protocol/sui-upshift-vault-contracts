/// Shared protocol registry owning role assignments and compatibility-version state.
/// Created only at publication; the publisher initially holds ProtocolAdminRole alone.
module upshift_vault::registry;

use std::type_name;
use upshift_vault::{
    auth::{Self, Auth},
    events,
    roles::{Self, Roles, ProtocolAdminRole, VaultCreatorRole},
    versioning::{Self, Versioning}
};

#[error(code = 0)]
const ELastProtocolAdmin: vector<u8> = b"Cannot revoke the last protocol administrator";

/// Singleton shared across vaults; protocol roles have no vault Owner.
public struct Registry has key {
    id: UID,
    versioning: Versioning,
    roles: Roles,
    protocol_admin_count: u64,
}

/// Create the singleton and grant only ProtocolAdminRole to the publisher.
fun init(ctx: &mut TxContext) {
    let mut roles = roles::new(option::none(), ctx);
    roles.grant<ProtocolAdminRole>(ctx.sender());
    let registry = Registry {
        id: object::new(ctx),
        versioning: versioning::new(),
        roles,
        protocol_admin_count: 1,
    };
    events::emit_role_granted(
        object::id(&registry),
        type_name::with_original_ids<ProtocolAdminRole>(),
        ctx.sender(),
    );
    transfer::share_object(registry);
}

/// Issue authorization for ctx.sender() after checking the current version.
/// Call this function to get the Auth struct for further restricted calls.
///
/// Example:
/// ```move
/// let auth = registry.auth<ProtocolAdminRole>(ctx);
/// registry.grant_protocol_admin(&auth, addr);
/// ```
///
/// Revocation prevents new Auth values; existing values last for this transaction.
public fun auth<Role: drop>(registry: &Registry, ctx: &TxContext): Auth<Registry, Role> {
    registry.assert_valid_version();
    auth::new(&registry.roles, ctx.sender())
}

/// Aborts if this package's compatibility version has been retired.
public fun assert_valid_version(registry: &Registry) {
    registry.versioning.assert_valid_version();
}

/// Reads remain available after this package's version has been retired.
public fun min_version(registry: &Registry): u64 {
    registry.versioning.min_version()
}

public fun roles(registry: &Registry): &Roles {
    &registry.roles
}

public fun protocol_admin_count(registry: &Registry): u64 {
    registry.protocol_admin_count
}

/// Retire every compatibility version older than the package being called; anyone may call.
/// Publishing a package with a higher version is the authorization, and only the holder of
/// the package's UpgradeCap can do that. The called package always remains valid.
/// A call that retires nothing changes no state and emits no event.
public fun retire_older_versions(registry: &mut Registry) {
    registry.assert_valid_version();
    let previous = registry.versioning.min_version();
    if (registry.versioning.retire_older_versions()) {
        events::emit_min_version_raised(
            object::id(registry),
            previous,
            registry.versioning.min_version(),
        );
    };
}

/// Grant protocol administration using transaction-scoped ProtocolAdmin authorization.
public fun grant_protocol_admin(
    registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    addr: address,
) {
    if (registry.grant_role<ProtocolAdminRole>(addr)) {
        registry.protocol_admin_count = registry.protocol_admin_count + 1;
    };
}

/// Revoke protocol administration while preserving at least one administrator.
public fun revoke_protocol_admin(
    registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    addr: address,
) {
    if (registry.revoke_role<ProtocolAdminRole>(addr)) {
        assert!(registry.protocol_admin_count > 1, ELastProtocolAdmin);
        registry.protocol_admin_count = registry.protocol_admin_count - 1;
    };
}

/// Vault creation is an explicit role, independent of protocol administration.
public fun grant_vault_creator(
    registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    addr: address,
) {
    registry.grant_role<VaultCreatorRole>(addr);
}

public fun revoke_vault_creator(
    registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    addr: address,
) {
    registry.revoke_role<VaultCreatorRole>(addr);
}

/// Borrow the UID for package-only derived vault creation after checking the version.
public(package) fun uid_mut(registry: &mut Registry): &mut UID {
    registry.assert_valid_version();
    &mut registry.id
}

/// Check the version, grant membership and emit only when membership changed.
fun grant_role<Role: drop>(registry: &mut Registry, addr: address): bool {
    registry.assert_valid_version();
    let granted = registry.roles.grant<Role>(addr);
    if (granted) {
        events::emit_role_granted(object::id(registry), type_name::with_original_ids<Role>(), addr);
    };
    granted
}

/// Check the version, revoke membership and emit only when membership changed.
fun revoke_role<Role: drop>(registry: &mut Registry, addr: address): bool {
    registry.assert_valid_version();
    let revoked = registry.roles.revoke<Role>(addr);
    if (revoked) {
        events::emit_role_revoked(object::id(registry), type_name::with_original_ids<Role>(), addr);
    };
    revoked
}

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}

#[test_only]
public fun set_min_version_for_testing(registry: &mut Registry, min_version: u64) {
    registry.versioning.set_min_version_for_testing(min_version);
}
