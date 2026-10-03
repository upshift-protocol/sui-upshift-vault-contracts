/// Defines the shared protocol registry with embedded compatibility-version state.
/// Provides protocol authorization and vault-creation role interfaces.
#[allow(unused_field)]
module upshift_vault::registry;

use sui::{package::UpgradeCap, vec_set::VecSet};
use upshift_vault::{auth::Auth, roles::{Roles, ProtocolAdminRole}, versioning::Versioning};

/// Shared singleton owning protocol roles and globally blocked package versions.
public struct Registry has key {
    id: UID,
    versioning: Versioning,
    roles: Roles,
}

/// Create and share the protocol registry.
/// Pending: bootstrap authority and initial protocol role assignments.
fun init(_ctx: &mut TxContext) {
    abort
}

/// Issue a scoped witness; aborts for a blocked version or missing sender role.
/// Pending: protocol role-management authority.
public fun auth<Role: drop>(_registry: &Registry, _ctx: &TxContext): Auth<Registry, Role> {
    abort
}

/// Aborts if the current package compatibility version is blocked.
public fun assert_valid_version(_registry: &Registry) {
    abort
}

public fun blocked_versions(_registry: &Registry): &VecSet<u64> {
    abort
}

public fun roles(_registry: &Registry): &Roles {
    abort
}

/// Block a compatibility version; aborts unless the UpgradeCap belongs to this package.
/// Pending: package upgrade authority and UpgradeCap custody.
public fun block_version(_registry: &mut Registry, _cap: &UpgradeCap, _version: u64) {
    abort
}

/// Unblock a compatibility version; require this package's UpgradeCap.
/// Pending: package upgrade authority and UpgradeCap custody.
public fun unblock_version(_registry: &mut Registry, _cap: &UpgradeCap, _version: u64) {
    abort
}

/// Grant protocol administration using the proposed ProtocolAdmin authorization.
/// Pending: protocol role-management authority and its relationship to vault ownership.
public fun grant_protocol_admin(
    _registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    _addr: address,
) {
    abort
}

/// Revoke protocol administration using the proposed ProtocolAdmin authorization.
/// Pending: protocol role-management authority and its relationship to vault ownership.
public fun revoke_protocol_admin(
    _registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    _addr: address,
) {
    abort
}

/// Grant vault creation permission under the proposed protocol role model.
/// Pending: creation and protocol role-management authority.
public fun grant_vault_creator(
    _registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    _addr: address,
) {
    abort
}

/// Revoke vault creation permission under the proposed protocol role model.
/// Pending: creation and protocol role-management authority.
public fun revoke_vault_creator(
    _registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    _addr: address,
) {
    abort
}

/// Borrow the Registry UID for package-only derived vault creation.
public(package) fun uid_mut(_registry: &mut Registry): &mut UID {
    abort
}
