/// Defines scheduled configuration changes stored under typed dynamic keys.
/// Provides package-only scheduling, execution and cancellation interfaces.

#[allow(unused_field)]
module upshift_vault::timelock;

use sui::clock::Clock;

/// Dynamic-field value with a fixed earliest execution time in Unix milliseconds.
public struct PendingChange<Value: store + drop> has drop, store {
    value: Value,
    ready_at_ms: u64,
}

/// Store one pending change per action key.
public(package) fun schedule<Key: copy + drop + store, Value: store + drop>(
    _parent: &mut UID,
    _key: Key,
    _value: Value,
    _delay_ms: u64,
    _clock: &Clock,
) {
    abort
}

/// Consume the scheduled value; aborts if absent or its timelock has not elapsed.
/// This draft gives scheduled changes no execution expiry.
public(package) fun execute<Key: copy + drop + store, Value: store + drop>(
    _parent: &mut UID,
    _key: Key,
    _clock: &Clock,
): Value {
    abort
}

/// Remove a scheduled value without executing it.
#[allow(unused_type_parameter)]
public(package) fun cancel<Key: copy + drop + store, Value: store + drop>(
    _parent: &mut UID,
    _key: Key,
) {
    abort
}

/// Return the scheduled Unix execution time in milliseconds, or None if absent.
#[allow(unused_type_parameter)]
public(package) fun ready_at_ms<Key: copy + drop + store, Value: store + drop>(
    _parent: &UID,
    _key: Key,
): Option<u64> {
    abort
}
