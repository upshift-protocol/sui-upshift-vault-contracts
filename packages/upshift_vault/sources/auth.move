// SPDX-License-Identifier: BUSL-1.1

/// Creates authorization values after checking role membership.
///
/// Intended Scope and Role combinations:
/// ├── Share: the vault's unique share type
/// │   ├── OwnerRole: vault configuration and administration
/// │   ├── OperatorRole: capital movements, deployed-AUM reporting and request expedition
/// │   └── PauserRole: pause only
/// └── Registry: protocol scope
///     ├── ProtocolAdminRole: protocol role management
///     └── VaultCreatorRole: vault creation
///
/// Issuance flow:
///   issuer: version check + object's Roles + ctx.sender()
///     -> auth::new<Scope, Role>: membership check
///     -> Auth<Scope, Role>(sender)
///     -> operation: version check + required &Auth<Scope, Role>
///
/// Scope is a type marker, not an object ID; the issuer binds it to the Roles state.
/// Share scope requires one vault per share type; Registry scope assumes a singleton.
/// Only trusted package code can issue Auth; public callers cannot choose its sender.
module upshift_vault::auth;

use upshift_vault::roles::Roles;

#[error(code = 0)]
const ENotAuthorized: vector<u8> = b"Sender does not hold the required role";

/// Proof that an address held Role in the issuer's Scope when authorization was issued.
/// Different Scope or Role types produce distinct authorization types.
/// Cannot be copied or stored.
/// Auth does not check package version or recheck membership when used.
/// Membership is a snapshot at issuance; revocation prevents new authorization,
/// but does not invalidate an existing value within the same transaction.
///   issue for A -> revoke/handover removes A's Role
///     existing Auth(A): usable; new Auth(A): rejected
public struct Auth<phantom Scope, phantom Role>(address) has drop;

/// Check the sender's role membership and return proof for restricted calls.
/// Aborts unless the sender holds Role in the supplied Roles state.
/// Callers must check the Registry version before issuing authorization.
/// The enclosing object binds Roles to Scope and supplies ctx.sender().
public(package) fun new<Scope, Role: drop>(roles: &Roles, sender: address): Auth<Scope, Role> {
    assert!(roles.has_role<Role>(sender), ENotAuthorized);
    Auth(sender)
}

/// Return the address whose role membership was checked.
public fun addr<Scope, Role>(auth: &Auth<Scope, Role>): address {
    auth.0
}
