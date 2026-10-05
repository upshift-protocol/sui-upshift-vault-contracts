/// Creates authorization values after checking role membership.
///
/// Scope and Role combinations used by this package:
/// ├── Share: the vault's unique share type
/// │   ├── OwnerRole: vault configuration and administration
/// │   └── OperatorRole: capital movements and deployed-AUM reporting
/// └── Registry: protocol scope
///     ├── ProtocolAdminRole: protocol role management
///     └── VaultCreatorRole: vault creation
module upshift_vault::auth;

use upshift_vault::roles::Roles;

#[error(code = 0)]
const ENotAuthorized: vector<u8> = b"Sender does not hold the required role";

/// Proof that an address holds Role within Scope for the current transaction.
/// Different Scope or Role types produce distinct authorization types.
/// Cannot be copied or stored.
/// Membership is a snapshot at issuance; revocation prevents new authorization,
/// but does not invalidate an existing value within the same transaction.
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
