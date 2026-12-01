// SPDX-License-Identifier: BUSL-1.1

/// Stores which addresses hold each role in a Vault or Registry.
/// Manages vault Owner replacement through nomination and acceptance.
///
/// Membership sources:
///   OwnerRole  -> owner == Some(addr)
///   other Role -> members contains RoleKey<Role>(addr)
/// Owner is never stored in members; ownership does not imply another role.
///
/// Owner handover, shown as (owner, pending_owner):
///   (Some(A), None) -- nominate(B, t) --> (Some(A), Some(B, t + 24h))
///   (Some(A), Some(B, deadline)) -- accept(B, now <= deadline) --> (Some(B), None)
///   (Some(A), Some(B, deadline)) -- cancel --> (Some(A), None)
/// A replacement nomination overwrites the pending nominee and restarts the deadline.
/// Expiry leaves Owner and nomination unchanged; protocol state has no Owner.
///
/// Package callers authorize mutations; this module checks state and target addresses.
/// addr/nominee identify targets. For acceptance, callers supply ctx.sender().
/// Nomination/acceptance timestamps must come from Clock at the public API boundary.
module upshift_vault::roles;

use std::type_name;
use sui::bag::{Self, Bag};

const OWNER_ACCEPTANCE_WINDOW_MS: u64 = 86_400_000; // 24 hours

#[error(code = 0)]
const EZeroAddress: vector<u8> = b"Role holder must not be the zero address";
#[error(code = 1)]
const EOwnerHandoverRequired: vector<u8> = b"Owner membership can only change through handover";
#[error(code = 2)]
const ENoOwner: vector<u8> = b"Protocol role state has no Owner to replace";
#[error(code = 3)]
const EAlreadyOwner: vector<u8> = b"Nominee is already the Owner";
#[error(code = 4)]
const ENoNomination: vector<u8> = b"No Owner nomination is pending";
#[error(code = 5)]
const ENotNominee: vector<u8> = b"Only the nominated address may accept ownership";
#[error(code = 6)]
const ENominationExpired: vector<u8> = b"Owner nomination has expired";
#[error(code = 7)]
const EDeadlineOverflow: vector<u8> = b"Owner acceptance deadline overflows";

/// Role membership and Owner handover state stored inside a Vault or Registry.
/// Owner membership is derived from owner; the Bag stores only ordinary roles.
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
/// Registry grants it to the publisher and preserves at least one administrator.
public struct ProtocolAdminRole has drop {}
/// Role for creating vaults.
/// Assigned explicitly by protocol administrators; creation/activation remains pending.
public struct VaultCreatorRole has drop {}
/// Role for configuring and administering a vault; held by exactly one address.
public struct OwnerRole has drop {}
/// Role for moving vault capital, reporting deployed AUM and expediting withdrawal requests.
public struct OperatorRole has drop {}
/// Role for pausing a vault, held by alerting systems; unpausing remains with the Owner.
public struct PauserRole has drop {}

/// Create role state with one vault Owner, or no Owner for protocol scope.
public(package) fun new(owner: Option<address>, ctx: &mut TxContext): Roles {
    owner.do_ref!(|addr| assert!(*addr != @0x0, EZeroAddress));
    Roles { members: bag::new(ctx), owner, pending_owner: option::none() }
}

/// Check typed membership without issuing authorization.
public fun has_role<Role: drop>(roles: &Roles, addr: address): bool {
    if (is_owner_role<Role>()) {
        roles.owner == option::some(addr)
    } else {
        roles.members.contains(RoleKey<Role>(addr))
    }
}

/// Vault roles have one Owner; protocol roles have none.
public fun owner(roles: &Roles): Option<address> {
    roles.owner
}

/// Return the stored nomination, which may have expired according to expires_at_ms.
public fun pending_owner(roles: &Roles): Option<OwnerNomination> {
    roles.pending_owner
}

/// Return the nominated successor Owner.
public fun nominee(nomination: &OwnerNomination): address {
    nomination.nominee
}

/// Return the Unix time in milliseconds after which the nomination can no longer be accepted.
public fun expires_at_ms(nomination: &OwnerNomination): u64 {
    nomination.expires_at_ms
}

/// Add ordinary typed membership; Owner replacement uses the handover path.
/// Repeated grants are a no-op. Authorization is checked by the enclosing object.
/// Returns whether membership changed.
public(package) fun grant<Role: drop>(roles: &mut Roles, addr: address): bool {
    assert!(!is_owner_role<Role>(), EOwnerHandoverRequired);
    assert!(addr != @0x0, EZeroAddress);
    let key = RoleKey<Role>(addr);
    let granted = !roles.members.contains(key);
    if (granted) {
        roles.members.add(key, true);
    };
    granted
}

/// Remove ordinary typed membership; do not remove the sole Owner.
/// Revoking absent ordinary membership is a no-op.
/// Returns whether membership changed.
public(package) fun revoke<Role: drop>(roles: &mut Roles, addr: address): bool {
    assert!(!is_owner_role<Role>(), EOwnerHandoverRequired);
    let key = RoleKey<Role>(addr);
    let revoked = roles.members.contains(key);
    if (revoked) {
        let _: bool = roles.members.remove(key);
    };
    revoked
}

/// Nominate a successor with a 24-hour acceptance deadline; preserve the current Owner.
/// A new nomination replaces any prior nomination and restarts its deadline.
public(package) fun nominate_owner(roles: &mut Roles, nominee: address, now_ms: u64) {
    assert!(roles.owner.is_some(), ENoOwner);
    assert!(nominee != @0x0, EZeroAddress);
    assert!(roles.owner != option::some(nominee), EAlreadyOwner);
    assert!(now_ms <= std::u64::max_value!() - OWNER_ACCEPTANCE_WINDOW_MS, EDeadlineOverflow);
    roles.pending_owner =
        option::some(OwnerNomination {
            nominee,
            expires_at_ms: now_ms + OWNER_ACCEPTANCE_WINDOW_MS,
        });
}

/// Clear and return the pending nomination, expired or not; preserve the current Owner.
public(package) fun cancel_owner_nomination(roles: &mut Roles): OwnerNomination {
    assert!(roles.pending_owner.is_some(), ENoNomination);
    roles.pending_owner.extract()
}

/// Atomically replace Owner membership and clear the nomination.
/// Aborts unless the sender is the nominee and the acceptance deadline has not passed.
/// The deadline itself is inclusive. Failed acceptance preserves Owner and nomination.
public(package) fun accept_owner(roles: &mut Roles, sender: address, now_ms: u64) {
    assert!(roles.owner.is_some(), ENoOwner);
    assert!(roles.pending_owner.is_some(), ENoNomination);
    let nomination = *roles.pending_owner.borrow();
    assert!(sender == nomination.nominee, ENotNominee);
    assert!(now_ms <= nomination.expires_at_ms, ENominationExpired);
    roles.owner = option::some(sender);
    roles.pending_owner = option::none();
}

/// Whether Role may pause a vault: the Owner or a Pauser.
public(package) fun can_pause<Role: drop>(): bool {
    is_owner_role<Role>() ||
        type_name::with_original_ids<Role>() == type_name::with_original_ids<PauserRole>()
}

fun is_owner_role<Role: drop>(): bool {
    type_name::with_original_ids<Role>() == type_name::with_original_ids<OwnerRole>()
}
