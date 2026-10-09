/// Defines scheduled configuration changes stored under typed dynamic keys.
/// Provides package-only scheduling, execution and cancellation interfaces.
///
/// One change may be pending per action key:
///   (none) -- schedule(v, t) --> (v, ready at t + delay)
///   (v, ready) -- schedule(w, u) --> (w, ready at u + delay)   replaces v, restarts the delay
///   (v, ready) -- execute(now >= ready) --> (none), returns v
///   (v, ready) -- cancel --> (none), returns v
/// The delay is fixed when the change is scheduled. A scheduled change never expires.
///
/// Callers authorize every operation and use each key with a single value type.
/// Naming another value type while a change is pending aborts EValueTypeMismatch.
module upshift_vault::timelock;

use sui::{clock::Clock, dynamic_field as df};

use fun assert_value_type as UID.assert_value_type;
use fun df::exists as UID.exists;
use fun df::exists_with_type as UID.exists_with_type;
use fun df::get_fold as UID.get_fold;
use fun df::remove_opt as UID.remove_opt;
use fun df::replace as UID.replace;
use fun remove as UID.remove;

#[error(code = 0)]
const ENotScheduled: vector<u8> = b"No change is scheduled for this action";
#[error(code = 1)]
const ENotReady: vector<u8> = b"Scheduled change is still timelocked";
#[error(code = 2)]
const EReadyTimeOverflow: vector<u8> = b"Scheduled execution time overflows";
#[error(code = 3)]
const EValueTypeMismatch: vector<u8> = b"Scheduled change has a different value type";

/// Dynamic-field value with a fixed earliest execution time in Unix milliseconds.
public struct PendingChange<Value: store + drop> has drop, store {
    value: Value,
    ready_at_ms: u64,
}

/// Store one pending change per action key.
/// A change already pending under the key is replaced and its delay restarts.
/// Returns the ready time in Unix milliseconds and the value that was replaced, if any.
public(package) fun schedule<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
    value: Value,
    delay_ms: u64,
    clock: &Clock,
): (u64, Option<Value>) {
    let ready_at_ms = clock
        .timestamp_ms()
        .checked_add(delay_ms)
        .destroy_or!(abort EReadyTimeOverflow);
    parent.assert_value_type<Key, Value>(key);
    let replaced = parent.replace<_, _, PendingChange<Value>>(
        key,
        PendingChange { value, ready_at_ms },
    );
    (ready_at_ms, replaced.map!(|PendingChange { value, .. }| value))
}

/// Consume the scheduled value; aborts if absent or its timelock has not elapsed.
/// This draft gives scheduled changes no execution expiry.
public(package) fun execute<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
    clock: &Clock,
): Value {
    let PendingChange { value, ready_at_ms } = parent.remove<Key, Value>(key);
    assert!(clock.timestamp_ms() >= ready_at_ms, ENotReady);
    value
}

/// Remove a scheduled value without executing it and return it; aborts if absent.
public(package) fun cancel<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
): Value {
    let PendingChange { value, .. } = parent.remove<Key, Value>(key);
    value
}

/// Return the scheduled Unix execution time in milliseconds, or None if absent.
public(package) fun ready_at_ms<Key: copy + drop + store, Value: store + drop>(
    parent: &UID,
    key: Key,
): Option<u64> {
    parent.assert_value_type<Key, Value>(key);
    parent.get_fold!<_, PendingChange<Value>, _>(
        key,
        option::none(),
        |change| option::some(change.ready_at_ms),
    )
}

/// Return a copy of the scheduled value, or None if absent.
public(package) fun pending_value<Key: copy + drop + store, Value: copy + store + drop>(
    parent: &UID,
    key: Key,
): Option<Value> {
    parent.assert_value_type<Key, Value>(key);
    parent.get_fold!<_, PendingChange<Value>, _>(
        key,
        option::none(),
        |change| option::some(change.value),
    )
}

/// Remove the pending change; aborts if absent.
fun remove<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
): PendingChange<Value> {
    parent.assert_value_type<Key, Value>(key);
    parent.remove_opt(key).destroy_or!(abort ENotScheduled)
}

/// Abort if the key holds a pending change of another value type.
fun assert_value_type<Key: copy + drop + store, Value: store + drop>(parent: &UID, key: Key) {
    assert!(
        !parent.exists(key) || parent.exists_with_type<Key, PendingChange<Value>>(key),
        EValueTypeMismatch,
    );
}
