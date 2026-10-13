# Formal specifications

Specifications of the core package for the [Sui Prover](https://github.com/asymptotic-code/sui-prover). The prover checks each one for every possible input, where a unit test checks the inputs it was given. Neither package here is published.

| Package | Covers |
|---|---|
| `packages/upshift_vault_specs` | Calculations: `share_math`, `fees`, `aum_limits`, `timelock` |
| `packages/upshift_vault_ledger_specs` | Ledger changes of the `vault` functions that move funds |

They are separate packages because the prover fails when the type invariants of the first meet the loop invariants of the second.

## What is proven

A = total assets, S = total supply.

| Module | Properties |
|---|---|
| `share_math` | A deposit mints floor(a·S/A) shares and a redemption pays floor(s·A/S) assets, at par while S = 0. Each aborts only for an undefined price or a result that does not fit. Depositing and redeeming at once returns no more than was paid. Neither a deposit nor a redemption lowers the price for the other holders. Redeeming the whole supply pays exactly A. |
| `fees` | The instant-redemption fee is rounded up and at most the gross amount. A management-fee accrual charges at most the assets and loses nothing to rounding: the fee and the carried remainder add up to what accrued. Each payout of a fee split is at most the amount times its collector's share. No rate ever exceeds 100%. Abort conditions are stated in full, except for the split. |
| `aum_limits` | A report is accepted exactly when it is within the per-report bound and the window's cumulative budget, and never from zero. Capital movements move the window's base and leave the counted sums alone. No bound ever exceeds 100%. |
| `timelock` | A scheduled change is ready after the delay and expires 14 days later; it executes only in between. |
| `share_math::share_price`, performance fee | The price is floor(10^decimals·A/S). The performance fee is zero at or below the watermark and floor(gain·rate/1,000,000) above it. Crystallizing sets the watermark to the price; settling never lowers it. |
| `vault` | For each function that moves funds, how idle capital, deployed AUM, share supply, the fee pool and the pending-request counters change when the call succeeds, including the fields that must not change. A redemption, instant or queued, takes floor(s·NAV/S) out of the NAV, so it never lowers the price for the holders who stay. Collecting fees leaves NAV unchanged. |

## What is assumed

- `std::u128::pow` returns base^exponent and aborts only on overflow. The prover cannot follow its loop. Everything in `watermark_specs` relies on this.
- A vault has its TreasuryCap attached. Creation attaches it and nothing removes it; each ledger spec proves that it is still attached afterwards.
- Time does not run backwards while an AUM window is open.

## What is not covered

- Abort conditions of the `vault` functions, authorization and events.
- `vault::request_withdrawal` and vault creation: the prover rejects functions that derive an object ID from the vault. The ledger step of a request, `open_request`, is proven on its own.
- Properties across objects, such as the pending-share counter matching the live requests. The random-walk unit tests cover these.
- The shares a deposit mints, at the level of the vault: the prover runs out of time. The `share_math` specs prove the conversion itself, and the ledger spec proves what a deposit moves.
- That the payouts of a fee split add up to at most the amount, as one statement: the prover runs out of time on the sum. It follows from the bound on each payout when the shares total 100%.

## Running

```sh
brew install asymptotic-code/sui-prover/sui-prover z3 dotnet@8
sui-prover --path packages/upshift_vault_specs
sui-prover --path packages/upshift_vault_ledger_specs
```

Each run ends with `Verification successful`. Do not pass the core package as `--path`: the prover would rewrite its `Move.lock`.

The prover takes its framework and specification library from the head of their branches. Last verified with sui-prover `949d1441`, its Sui framework fork at `a30b3efc` (Sui 1.81.0) and Z3 5.1.0. If the prover reports errors inside its own `sui-specs` package, the installed binary is older than that library: rebuild it with `brew reinstall --build-from-source asymptotic-code/sui-prover/sui-prover`.

## Maintaining

- A function can have one spec. A proven spec stands in for its function wherever another spec calls it.
- The ledger package repeats two `share_math` specs, which stand in for the conversions inside `redeem` and `finalize_withdrawal_checked`. Keep them identical to those in `upshift_vault_specs`.
- A spec can pass while proving nothing. After writing or changing one, add `ensures(1u64 == 2u64);` to it alone and check that the prover rejects it.
- The loop invariants in `vault_specs` name compiler-generated variables (`v__4`, `v2`). When the body of `deposit`, `collect_fees` or `pay_from_idle` changes, the prover lists the names it now expects.
- A function added to `fees` or `aum_limits` that returns or changes the state needs a spec, so that the rate bounds are checked for it.
- prettier-move cannot parse the spec attributes. Format these files by hand: four spaces, 100 columns.
