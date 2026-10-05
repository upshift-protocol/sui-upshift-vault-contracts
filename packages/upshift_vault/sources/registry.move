/// Shared protocol registry owning role assignments and compatibility-version state.
/// Created only at publication; the publisher initially holds ProtocolAdminRole alone.
module upshift_vault::registry;

use std::type_name;
use sui::{package::UpgradeCap, vec_set::VecSet};
use upshift_vault::{
    auth::{Self, Auth},
    events,
    roles::{Self, Roles, ProtocolAdminRole, VaultCreatorRole},
    versioning::{Self, Versioning}
};

#[error(code = 0)]
const EWrongUpgradeCap: vector<u8> = b"UpgradeCap does not authorize this Registry's package";
#[error(code = 1)]
const EUpgradeCapAlreadyBound: vector<u8> = b"Registry UpgradeCap has already been bound";
#[error(code = 2)]
const EUpgradeCapNotBound: vector<u8> = b"Bind the package UpgradeCap before managing versions";
#[error(code = 3)]
const ELastProtocolAdmin: vector<u8> = b"Cannot revoke the last protocol administrator";

/// Singleton shared across vaults; protocol roles have no vault Owner.
/// The bound UpgradeCap ID stays constant when its package ID changes on upgrade.
public struct Registry has key {
    id: UID,
    versioning: Versioning,
    roles: Roles,
    protocol_admin_count: u64,
    upgrade_cap_id: Option<ID>,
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
        upgrade_cap_id: option::none(),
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

/// Aborts if the current package compatibility version is blocked.
public fun assert_valid_version(registry: &Registry) {
    registry.versioning.assert_valid_version();
}

/// Reads remain available even while the current version is blocked.
public fun blocked_versions(registry: &Registry): &VecSet<u64> {
    registry.versioning.blocked_versions()
}

public fun roles(registry: &Registry): &Roles {
    &registry.roles
}

public fun protocol_admin_count(registry: &Registry): u64 {
    registry.protocol_admin_count
}

public fun upgrade_cap_id(registry: &Registry): Option<ID> {
    registry.upgrade_cap_id
}

/// Bind this package's UpgradeCap once, before the first package upgrade.
/// Its current package must still be the original package defining Registry.
/// Possession of the matching cap authorizes binding; ProtocolAdminRole alone does not.
public fun bind_upgrade_cap(registry: &mut Registry, cap: &UpgradeCap) {
    assert!(registry.upgrade_cap_id.is_none(), EUpgradeCapAlreadyBound);
    assert!(cap.package().to_address() == type_name::original_id<Registry>(), EWrongUpgradeCap);
    let cap_id = object::id(cap);
    registry.upgrade_cap_id = option::some(cap_id);
    events::emit_upgrade_cap_bound(object::id(registry), cap_id);
}

/// Manage versions with the bound UpgradeCap, including while this version is blocked.
/// Repeated blocks do not change state or emit an event.
public fun block_version(registry: &mut Registry, cap: &UpgradeCap, version: u64) {
    registry.assert_upgrade_cap(cap);
    if (registry.versioning.block_version(version)) {
        events::emit_version_blocked(object::id(registry), version);
    };
}

/// Allow recovery with the bound UpgradeCap while this version is blocked.
/// Unblocking an absent version does not change state or emit an event.
public fun unblock_version(registry: &mut Registry, cap: &UpgradeCap, version: u64) {
    registry.assert_upgrade_cap(cap);
    if (registry.versioning.unblock_version(version)) {
        events::emit_version_unblocked(object::id(registry), version);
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

fun assert_upgrade_cap(registry: &Registry, cap: &UpgradeCap) {
    assert!(registry.upgrade_cap_id.is_some(), EUpgradeCapNotBound);
    assert!(registry.upgrade_cap_id == option::some(object::id(cap)), EWrongUpgradeCap);
}

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}
