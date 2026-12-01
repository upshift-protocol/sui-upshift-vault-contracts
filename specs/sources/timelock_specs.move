// SPDX-License-Identifier: BUSL-1.1

/// Proves when a scheduled change becomes ready and expires, that it executes only in
/// between, and that executing or cancelling it removes it. Abort conditions are not
/// specified.
module upshift_vault_specs::timelock_specs;

use sui::{clock::Clock, dynamic_field as df};
use upshift_vault::timelock::{Self, PendingChange};

#[mode(spec), ext(spec_only)]
use prover::prover::{ensures, requires};

/// How long a change stays executable once it is ready: 14 days.
#[mode(spec), ext(spec_only)]
const EXECUTION_WINDOW_MS: u64 = 1_209_600_000;

/// A scheduled change is stored as ready after the delay and as expiring 14 days later, and
/// the ready time is what the call returns.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::timelock::schedule))]
fun schedule_spec<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
    value: Value,
    delay_ms: u64,
    clock: &Clock,
): (u64, Option<Value>) {
    let now_ms = clock.timestamp_ms();
    let (ready_at_ms, replaced) = timelock::schedule(parent, key, value, delay_ms, clock);
    // Stated first: the reads below abort unless the change is stored under the key.
    ensures(df::exists_with_type<Key, PendingChange<Value>>(parent, key));
    let (ready, expires) = (
        timelock::ready_at_ms<Key, Value>(parent, key),
        timelock::expires_at_ms<Key, Value>(parent, key),
    );
    ensures(ready_at_ms.to_int() == now_ms.to_int().add(delay_ms.to_int()));
    // What is stored, and what execute will check, is that same time.
    ensures(ready.is_some());
    if (ready.is_some()) {
        ensures(*ready.borrow() == ready_at_ms);
    };
    ensures(expires.is_some());
    if (expires.is_some()) {
        ensures(
            (*expires.borrow()).to_int() ==
            ready_at_ms.to_int().add(EXECUTION_WINDOW_MS.to_int()),
        );
    };
    (ready_at_ms, replaced)
}

/// A change executes only from its ready time until just before its expiry, and is then no
/// longer pending.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::timelock::execute))]
fun execute_spec<Key: copy + drop + store, Value: store + drop>(
    parent: &mut UID,
    key: Key,
    clock: &Clock,
): Value {
    // With a value of another type under the key, the reads below abort, and so does execute.
    requires(
        !df::exists(parent, key) ||
        df::exists_with_type<Key, PendingChange<Value>>(parent, key),
    );
    let now_ms = clock.timestamp_ms();
    let (ready, expires) = (
        timelock::ready_at_ms<Key, Value>(parent, key),
        timelock::expires_at_ms<Key, Value>(parent, key),
    );
    let value = timelock::execute<Key, Value>(parent, key, clock);
    ensures(ready.is_some() && expires.is_some());
    if (ready.is_some() && expires.is_some()) {
        ensures(*ready.borrow() <= now_ms && now_ms < *expires.borrow());
    };
    ensures(!df::exists_with_type<Key, PendingChange<Value>>(parent, key));
    value
}

/// A cancelled change is no longer pending.
#[mode(spec), ext(spec(prove, ignore_abort, target = upshift_vault::timelock::cancel))]
fun cancel_spec<Key: copy + drop + store, Value: store + drop>(parent: &mut UID, key: Key): Value {
    let value = timelock::cancel<Key, Value>(parent, key);
    ensures(!df::exists_with_type<Key, PendingChange<Value>>(parent, key));
    value
}
