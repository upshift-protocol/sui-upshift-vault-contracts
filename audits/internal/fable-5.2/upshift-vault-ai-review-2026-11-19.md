# Upshift Vault Security Review

Sui Move · `upshift-protocol/sui-upshift-vault-contracts` · branch `develop` at `ec31217` · 19 November 2026 · AI-assisted review

No unprivileged caller can take funds or bypass a role. The one new exploitable finding needs the Operator key: an Operator can take value from holders in a single transaction. The other findings are design or hardening points, and most are already described in the package README.

| Medium | Low | Informational | Unit tests |
| ------ | --- | ------------- | ---------- |
| 2      | 7   | 4             | 768 / 768  |

## Scope and method

- **Read in full:** every module in `packages/upshift_vault/sources`, `upshift_share_template/sources/share.move`, the PAS dependency at its pinned revision `3219d60c`, the formal specs, the package README and the runbooks.
- **Run:** the core package's unit tests, and one temporary proof-of-concept test for M-1, removed afterwards.
- **Not run:** the prover (`sui-prover` was not installed), so the spec comments come from reading the specs. M-2 was confirmed by reading the code, not by a test.

## Medium

### M-1 An Operator can take value from holders atomically, leaving deployed AUM unchanged

`operator_update_aum` (`vault.move:738`) can be called twice in one transaction, around the Operator's own deposit. The decrease and increase budgets are separate, so a markdown and its reversal both fit inside the default bounds. `operator_expedite_withdrawal` (`vault.move:980`) then removes the cooldown on the Operator's own request.

**Confirmed by test**, with the default bounds (+10% / −5%), a queue vault and a 1-day cooldown:

1. Alice holds 1,000,000. 900,000 is deployed and 100,000 is idle.
2. The Operator reports deployed AUM 900,000 → 855,000.
3. The Operator deposits 1,000,000 at the lowered price.
4. The Operator reports back to 900,000.
5. The Operator requests a withdrawal, expedites its own request and finalizes.

| Paid to the Operator for 1,000,000 in | Alice's NAV, down from 1,000,000 | Deployed AUM, unchanged |
| ------------------------------------- | -------------------------------- | ----------------------- |
| 1,023,017                             | 976,983                          | 900,000                 |

- **Size:** up to roughly the cumulative decrease bound times deployed AUM per 24-hour window, and about twice that across a window boundary.
- **Funding:** the Operator's own deposit supplies the idle liquidity, so the capital can be borrowed.
- **Instant-redemption vaults:** the same works with `redeem`, less the instant fee.
- **Docs:** `docs/runbooks/incident-response.md:111` says a compromised Operator "cannot pay itself". That is not accurate.

Severity is Medium because it needs the Operator key, but the report bounds exist to contain exactly that key.

Suggested fixes, in order of value:

- Make an AUM change unusable for pricing in the transaction that reports it: refuse mint and burn at the report's timestamp, or make the report two-step.
- Leave expedition to the Owner, or refuse to expedite a request created after the last report.
- Set the bounds near real daily yield rather than 5–10%.
- Correct the runbook sentence.

### M-2 The management fee is charged on current NAV for time before the deposit arrived

`accrue_management_fee` (`fees.move:246`) charges current NAV for the whole time since the last charge. `deposit`, `redeem`, finalization and AUM reports do not accrue first, and the timestamp starts at vault creation.

- A vault that sits empty for 30 days at a 2% rate takes about 0.16% of the first deposits at the next charge.
- A holder who leaves just before a charge pays nothing for the elapsed period.

The README tells callers to charge before depositing, but `coin_entry::deposit` does not enforce it.

Suggested fix: call `vault.accrue_management_fee(clock)` at the top of `deposit`, `redeem`, `finalize_withdrawal_checked` and `operator_update_aum`.

## Low

### L-1 The performance fee can be skipped atomically

Anyone may call `charge_performance_fees` (`vault.move:780`), so a holder can redeem, charge and re-deposit in one transaction where instant redemption is cheap. The README covers leaving before a charge but not the atomic form. A charge with a tiny gain also restarts the watermark window.

### L-2 The timelock covers only the management fee

The performance rate (up to 100%, applied to uncharged gains), the instant fee (up to 100%), fee recipients, subaccounts and Operators all change at once. `timelock_delay_ms` may be 0 and has no setter.

### L-3 A pause does not stop `operator_withdraw`

A Pauser cannot contain a compromised Operator. Only the Owner's revocation does.

### L-4 Third-party finalization has no price floor set by the request owner

Anyone may finalize at once when no finalizer is named, and after one day otherwise, with `min_assets_out` of 0. Storing a minimum on the request would fix it.

### L-5 A Coin vault's creator can keep a PAS policy over the share

Before creation, the holder of the TreasuryCap can call `policy::new_for_currency` with clawback enabled and keep the PolicyCap. `vault::new` checks for a regulated currency (`vault.move:219`) but not for an existing PAS policy. Only shares later placed in PAS accounts are affected.

### L-6 The creator stays Owner indefinitely if the nominee never accepts

The vault takes deposits meanwhile. Starting paused until acceptance would remove the window.

### L-7 No recovery from a lost Owner key

If a Pauser pauses and the Owner key is lost, deposits, redemptions and finalization stay blocked until a package upgrade.

## Informational

- **I-1** `ConfigUpdated` carries only the action name, so a monitor cannot see old and new fee rates from the event.
- **I-2** Replacing a scheduled management-fee change emits no event for the value it replaced.
- **I-3** With shares outstanding, zero NAV and zero deployed AUM, the vault cannot be recapitalized: deposits abort, `operator_deposit` is capped at deployed AUM and nothing can be reported from zero.
- **I-4** Already documented, with only operational mitigations: share inflation at tiny supply, PAS allocations counting deposits rather than holdings, the fixed AUM window, and permissionless `retire_older_versions`.

## Checked and found sound

- **Authorization:** `Auth` can only be issued by the package, is scoped by share type with one vault per share, and every state-changing entry checks the version.
- **Share math:** both conversions round for the vault. Direct transfers to the vault address do not enter the ledger.
- **Capabilities:** the TreasuryCap, MetadataCap and PolicyCap are never exposed after creation.
- **PAS paths:** the three approval types can only be built in `pas_entry`, so shares leave an account only through redeem, request, listed transfer or the Owner's clawback.
- **Withdrawal requests:** they are bound to their vault and owner, and cannot be transferred or left unshared.
- **Timelock:** execution accrues at the old rate first, and a replacement restarts the delay.

## Formal spec gaps

- **Authorization and abort conditions:** not covered for any `vault` or `pas_entry` function, as the specs README states.
- **Unspecified modules:** `roles`, `registry`, `auth`, `versioning` and `withdrawal` have no specs. Their state machines are small and provable: Owner handover, an admin count of at least 1, the minimum version only rising, eligibility only moving earlier.
- **Performance fee:** nothing proves the fee is at most the gain, or that NAV after a charge stays at or above the old watermark's value.
- **Pause:** no spec states what a paused vault cannot do.
- **Sequences:** every spec is single-call, so M-1 and M-2 are invisible to them. A spec that a report followed by its reversal leaves every holder's claim unchanged would have caught M-1.
- **Other uncovered state:** PAS allocations, seizure and clawback, and the match between `pending_shares` and live requests.
