# Formal specifications

Specifications of the core package for the [Sui Prover](https://github.com/asymptotic-code/sui-prover). The prover checks each one for every possible input, where a unit test checks the inputs it was given. This package, `upshift_vault_specs`, is not published, and it does not build with the ordinary Sui CLI: it uses the prover's standard library.

## What is proven

A = total assets, S = total supply, NAV = idle + deployed − fee pool. "In full" means the spec also states exactly when the function aborts; the other specs state what holds when the call succeeds.

| Module | Properties |
|---|---|
| `share_math` | In full: a deposit mints floor(a·S/A) shares and a redemption pays floor(s·A/S) assets, at par while S = 0; redeeming the whole supply pays exactly A. With shares outstanding, depositing and redeeming at once returns no more than was paid, and neither a deposit nor a redemption lowers the price for the other holders. |
| `fees` | In full: the instant-redemption fee is rounded up and, at a rate of at most 100%, at most the gross amount; a management-fee accrual charges at most the assets and, below that cap, loses nothing to rounding: the fee and the carried remainder add up to what accrued; a rate setter rejects exactly the rates above 100%, and a performance rate above zero that has no recipient. A fee split pays one amount for each collector, each at most the amount times that collector's share, and at most the amount in total when the list is empty or its shares add up to 100%. A fee state is valid when no rate exceeds 100% and each list of collectors is empty or has shares that add up to 100%: a new fee state is valid, and every function that changes one keeps it valid. Each setter stores what it is given. |
| `fees`, performance fee | The share price is floor(10^decimals·A/S). The performance fee is zero at or below the watermark and floor(gain·rate/1,000,000) above it. A crystallization returns that fee and sets the watermark to the price. |
| `aum_limits` | In full: a report that changes the value is accepted exactly when it starts from a value above zero, is within the per-report bound, keeps its direction within the cumulative budget of the window and does not carry a time before the open window started; what it leaves in the window, including when the window opened. Capital movements move the window's base and nothing else. The setters store what they are given. New limits have no bound above 100%, and every function that changes limits keeps it so; the spec of a report takes that as given. |
| `timelock` | A scheduled change is stored as ready after the delay and as expiring 14 days later; it executes only in between. Executing or cancelling it removes it. |
| `vault` | For `operator_withdraw`, `operator_deposit`, `operator_update_aum`, `deposit`, `redeem`, `finalize_withdrawal_checked`, `cancel_withdrawal`, `charge_management_fee`, `collect_fees`, `charge_performance_fees` and the helpers `open_request`, `accrue_management_fee` and `pay_from_idle`: how idle capital, deployed AUM, share supply, the fee pool and the pending-request counters change, including the fields that must not change. Exactly: `operator_withdraw`, `operator_deposit`, `operator_update_aum`, `deposit`, `cancel_withdrawal`, and the supply and counters everywhere. `collect_fees` takes the same amount out of idle and the fee pool, so NAV is unchanged. A deposit mints at par with no shares outstanding and floor(a·S/NAV) otherwise. A redemption, instant or queued, takes floor(s·NAV/S) out of the NAV. Neither lowers the price for the other holders. A management-fee accrual adds at most the NAV to the fee pool, and an instant redemption adds the instant-redemption fee on what it takes out of the NAV. A performance-fee charge takes at most the performance fee out of idle capital when the recipients' list is empty or its shares add up to 100%, as in every valid fee state. |

## What is assumed

- `std::u128::pow` returns base^exponent and aborts only on overflow. The prover cannot follow its loop. The specs of the share price and of everything about the performance fee rely on this.
- A vault has its TreasuryCap attached. Creation attaches it and nothing removes it; each `vault` spec proves that it is still attached afterwards.

## What is not covered

- Abort conditions of the `vault` functions, authorization and events.
- `vault::request_withdrawal`, `vault::execute_management_fee_change` and vault creation: the prover rejects functions that use a dynamic field of the vault in certain ways. What the first two do to the ledger is proven on the helpers they call, `open_request` and `accrue_management_fee`.
- Properties across objects, such as the pending-share counter matching the live requests. The random-walk unit tests cover these.

## Running

```sh
brew install --build-from-source asymptotic-code/sui-prover/sui-prover
sui-prover --path specs
```

The run takes about two minutes and ends with `Verification successful`. Do not pass the core package as `--path`: the prover would rewrite its `Move.lock`.

CI runs the same check whenever `specs/` or the core package changes, with the versions below pinned in `.github/workflows/prover.yml`.

The prover takes its framework and specification library from the head of their branches. Last verified with sui-prover `949d1441`, its Sui framework fork at `a30b3efc` (Sui 1.81.0) and Z3 5.1.0, with PAS at `3219d60c` (a dependency of the core). The first command builds the prover from source: the published binary can be older than that library, and then the prover reports errors inside its own `sui-specs` package.

## Maintaining

How these specs are built, so that a new one proves quickly and every time:

- A function can have one spec. A proven spec stands in for its function wherever another spec calls it.
- Keep the specs of functions that call each other in one module. The prover uses the spec of a function that has a loop, and an assumed spec, only inside the module that declares it. This is why the specs of `fees` and of `vault` share a module.
- Write each formula once, as a function marked `uninterpreted`, and state every spec through it. Name it as `interpreted` only where its definition is needed: in the spec that ties it to the implementation and in the lemmas about it. Elsewhere the prover then treats two uses with the same arguments as the same value and does not redo the arithmetic.
- State a quotient as an equality with a division, not as two inequalities.
- Keep loops out of specs, and out of functions that do more than loop: a sum belongs in a function of its own, with a loop invariant and a spec. A lemma is a function whose body only counts through a vector; its spec states what holds at the end, and other specs call the function to use that.
- A spec can pass while proving nothing. After writing or changing one, add `ensures(1u64 == 2u64);` to it alone and check that the prover rejects it. A timeout is not a rejection.
- A proof that passes only some of the time is not done: run it several times.

What to keep in step:

- The versions pinned in `.github/workflows/prover.yml` and the "Last verified with" line under Running: move them together.
- Loop invariants name variables of the function they belong to, some of them generated by the compiler (`v2` in `pay_from_idle`; `r`, `i` and `stop` inside the standard loop macros). When such a function's body changes, the prover lists the names it now expects.
- A function added to `fees` or `aum_limits` that returns or changes the state needs a spec that proves the state valid afterwards, as the specs of the existing ones do with `is_valid_fee_state` and `are_valid_limits`. Nothing checks this for a function without one. The prover's own type invariants are not used: it crashes when a package holds one for either state together with a spec that takes the vault, which holds both.
- Do not name a helper `<type>_inv`: the prover takes a function with such a name for a type invariant.
- prettier-move cannot parse the spec attributes. Format these files by hand: four spaces, 100 columns.
