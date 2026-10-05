/// Stores which addresses hold each role in a Vault or Registry.
/// Manages vault Owner replacement through nomination and acceptance.

#[allow(unused_field)]
module upshift_vault::roles;

use sui::bag::Bag;

/// Role membership and Owner handover state stored inside a Vault or Registry.
public struct Roles has store {
    members: Bag,
    owner: Option<address>,
    pending_owner: Option<OwnerNomination>,
}

/// Proposed successor and acceptance deadline, measured in Unix milliseconds.
public struct OwnerNomination has copy, drop, store {
    nominee: address,
    expires_at_ms: u64,
}

/// Identifies membership by role type and address.
public struct RoleKey<phantom Role>(address) has copy, drop, store;
/// Role for managing protocol role assignments.
/// Pending: bootstrap and role-management authority.
public struct ProtocolAdminRole has drop {}
/// Role for creating vaults.
/// Pending: creation and activation authority.
public struct VaultCreatorRole has drop {}
/// Role for configuring and administering a vault; held by exactly one address.
public struct OwnerRole has drop {}
/// Role for moving vault capital and reporting deployed AUM.
public struct OperatorRole has drop {}

/// Create role state with one vault Owner, or no Owner for protocol scope.
public(package) fun new(_owner: Option<address>, _ctx: &mut TxContext): Roles {
    abort
}

/// Check typed membership without issuing authorization.
#[allow(unused_type_parameter)]
public fun has_role<Role: drop>(_roles: &Roles, _addr: address): bool {
    abort
}

/// Vault roles have one Owner; protocol roles have none.
public fun owner(_roles: &Roles): Option<address> {
    abort
}

public fun pending_owner(_roles: &Roles): Option<OwnerNomination> {
    abort
}

public fun nominee(_nomination: &OwnerNomination): address {
    abort
}

public fun expires_at_ms(_nomination: &OwnerNomination): u64 {
    abort
}

/// Add ordinary typed membership; Owner replacement uses the handover path.
#[allow(unused_type_parameter)]
public(package) fun grant<Role: drop>(_roles: &mut Roles, _addr: address) {
    abort
}

/// Remove ordinary typed membership; do not remove the sole Owner.
#[allow(unused_type_parameter)]
public(package) fun revoke<Role: drop>(_roles: &mut Roles, _addr: address) {
    abort
}

/// Nominate a successor with a 24-hour acceptance deadline; preserve the current Owner.
public(package) fun nominate_owner(_roles: &mut Roles, _nominee: address, _now_ms: u64) {
    abort
}

/// Atomically replace Owner membership and clear the nomination.
/// Aborts unless the sender is the nominee and the acceptance deadline has not passed.
public(package) fun accept_owner(_roles: &mut Roles, _sender: address, _now_ms: u64) {
    abort
}
