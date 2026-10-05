/// Creates authorization values after checking role membership.
///
/// Scope and Role combinations used by this package:
/// ├── Share: the vault's unique share type
/// │   ├── OwnerRole: vault configuration and administration
/// │   └── OperatorRole: capital movements and deployed-AUM reporting
/// └── Registry: protocol scope
///     ├── ProtocolAdminRole: protocol role management
///     └── VaultCreatorRole: vault creation
#[allow(unused_field)]
module upshift_vault::auth;

use upshift_vault::roles::Roles;

/// Proof that an address holds Role within Scope for the current transaction.
/// Different Scope or Role types produce distinct authorization types.
/// Cannot be copied or stored.
public struct Auth<phantom Scope, phantom Role>(address) has drop;

/// Check the sender's role membership and return proof for restricted calls.
/// Aborts unless the sender holds Role in the supplied Roles state.
/// Callers must check the Registry version before issuing authorization.
public(package) fun new<Scope, Role: drop>(_roles: &Roles, _sender: address): Auth<Scope, Role> {
    abort
}

/// Return the address whose role membership was checked.
public fun addr<Scope, Role>(_auth: &Auth<Scope, Role>): address {
    abort
}
