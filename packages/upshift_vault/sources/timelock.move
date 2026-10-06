/// Defines scheduled configuration changes stored under typed dynamic keys.
/// Provides package-only scheduling, execution and cancellation interfaces.
///
/// One change may be pending per action key:
///   (none) -- schedule(v, t) --> (v, ready at t + delay)
///   (v, ready) -- schedule(w, u) --> (w, ready at u + delay)   replaces v, restarts the delay
///   (v, ready) -- execute(now >= ready) --> (none), returns v
///   (v, ready) -- cancel --> (none)
/// The delay is fixed when the change is scheduled. A scheduled change never expires.
///
/// Callers authorize every operation and use each key with a single value type.
module upshift_vault::timelock;

use sui::{clock::Clock, dynamic_field as df};

#[error(code = 0)]
const ENotScheduled: vector<u8> = b"No change is scheduled for this action";
#[error(code = 1)]
const ENotReady: vector<u8> = b"Scheduled change is still timelocked";
#[error(code = 2)]
const EReadyTimeOverflow: vector<u8> = b"Scheduled execution time overflows";

/// Dynamic-field value with a fixed earliest execution time in Unix milliseconds.
public struct PendingChange<Value: store + drop> has drop, store {
    value: Value,
    ready_at_ms: u64,
}

/// Store one pending change per action key.
/// A change already pending under the key is replaced and its delay restarts.
public(package) fun schedule<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
    value: Value,
    delay_ms: u64,
    clock: &Clock,
) {
    let ready_at_ms = clock
        .timestamp_ms()
        .checked_add(delay_ms)
        .destroy_or!(abort EReadyTimeOverflow);
    df::remove_opt<Key, PendingChange<Value>>(parent, key);
    df::add(parent, key, PendingChange { value, ready_at_ms });
}

/// Consume the scheduled value; aborts if absent or its timelock has not elapsed.
/// This draft gives scheduled changes no execution expiry.
public(package) fun execute<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
    clock: &Clock,
): Value {
    assert!(df::exists(parent, key), ENotScheduled);
    let PendingChange<Value> { value, ready_at_ms } = df::remove(parent, key);
    assert!(clock.timestamp_ms() >= ready_at_ms, ENotReady);
    value
}

/// Remove a scheduled value without executing it; aborts if absent.
public(package) fun cancel<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
) {
    assert!(df::exists(parent, key), ENotScheduled);
    df::remove<Key, PendingChange<Value>>(parent, key);
}

/// Return the scheduled Unix execution time in milliseconds, or None if absent.
public(package) fun ready_at_ms<Key: copy + drop + store, Value: store + drop>(
    parent: &UID,
    key: Key,
): Option<u64> {
    if (!df::exists(parent, key)) return option::none();
    option::some(df::borrow<Key, PendingChange<Value>>(parent, key).ready_at_ms)
}

/// Return a copy of the scheduled value, or None if absent.
public(package) fun pending_value<Key: copy + drop + store, Value: copy + store + drop>(
    parent: &UID,
    key: Key,
): Option<Value> {
    if (!df::exists(parent, key)) return option::none();
    option::some(df::borrow<Key, PendingChange<Value>>(parent, key).value)
}
