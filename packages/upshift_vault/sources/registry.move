// SPDX-License-Identifier: BUSL-1.1

/// Shared protocol registry owning role assignments and compatibility-version state.
/// Created only at publication; the publisher initially holds ProtocolAdminRole alone.
///
/// A new ProtocolAdmin is proposed by an existing one and holds the role only once it accepts,
/// so a mistyped address never becomes an administrator, and the last-admin guard counts only
/// addresses that have signed.
module upshift_vault::registry;

use std::type_name;
use sui::vec_set::{Self, VecSet};
use upshift_vault::{
    auth::{Self, Auth},
    events,
    roles::{Self, Roles, ProtocolAdminRole, VaultCreatorRole},
    versioning::{Self, Versioning}
};

use fun auth::new as Roles.new_auth;

#[error(code = 0)]
const ELastProtocolAdmin: vector<u8> = b"Cannot revoke the last protocol administrator";
#[error(code = 1)]
const EZeroAddress: vector<u8> = b"Protocol administrator must not be the zero address";
#[error(code = 2)]
const ENotProposed: vector<u8> = b"Address has no pending protocol administrator proposal";

/// Singleton shared across vaults; protocol roles have no vault Owner.
public struct Registry has key {
    id: UID,
    versioning: Versioning,
    roles: Roles,
    /// Counts accepted administrators only; proposals are not counted.
    protocol_admin_count: u64,
    /// Proposed administrators that have not accepted. A proposal does not expire.
    pending_protocol_admins: VecSet<address>,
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
        pending_protocol_admins: vec_set::empty(),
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
    registry.roles.new_auth(ctx.sender())
}

/// Aborts if this package's compatibility version has been retired.
public fun assert_valid_version(registry: &Registry) {
    registry.versioning.assert_valid_version();
}

/// Reads remain available after this package's version has been retired.
public fun min_version(registry: &Registry): u64 {
    registry.versioning.min_version()
}

/// Return the protocol role assignments; they have no Owner.
public fun roles(registry: &Registry): &Roles {
    &registry.roles
}

/// Return the number of accepted ProtocolAdmins; pending proposals are not counted.
public fun protocol_admin_count(registry: &Registry): u64 {
    registry.protocol_admin_count
}

/// Return whether `addr` has been proposed as ProtocolAdmin and has not yet accepted.
public fun is_pending_protocol_admin(registry: &Registry, addr: address): bool {
    registry.pending_protocol_admins.contains(&addr)
}

/// Retire every version older than the package being called. Anyone may call:
/// publishing a higher version is the authorization. No-op calls emit no event.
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

/// Propose an address for protocol administration; it holds the role once it accepts.
/// Proposing a current administrator or a pending address changes nothing.
/// Aborts for the zero address.
public fun propose_protocol_admin(
    registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    addr: address,
) {
    registry.assert_valid_version();
    assert!(addr != @0x0, EZeroAddress);
    if (
        registry.roles.has_role<ProtocolAdminRole>(addr) ||
        registry.pending_protocol_admins.contains(&addr)
    ) return;
    registry.pending_protocol_admins.insert(addr);
    events::emit_protocol_admin_proposed(object::id(registry), addr);
}

/// Withdraw a pending proposal; an address without one changes nothing.
public fun cancel_protocol_admin_proposal(
    registry: &mut Registry,
    _auth: &Auth<Registry, ProtocolAdminRole>,
    addr: address,
) {
    registry.assert_valid_version();
    if (!registry.pending_protocol_admins.contains(&addr)) return;
    registry.pending_protocol_admins.remove(&addr);
    events::emit_protocol_admin_proposal_cancelled(object::id(registry), addr);
}

/// Accept a pending proposal as its sender, and only then hold and count as ProtocolAdmin.
/// Aborts when the sender has no pending proposal.
public fun accept_protocol_admin(registry: &mut Registry, ctx: &TxContext) {
    let addr = ctx.sender();
    assert!(registry.pending_protocol_admins.contains(&addr), ENotProposed);
    registry.pending_protocol_admins.remove(&addr);
    registry.grant_role<ProtocolAdminRole>(addr);
    registry.protocol_admin_count = registry.protocol_admin_count + 1;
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

/// Revoke vault creation; revoking an address without the role is a no-op.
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
