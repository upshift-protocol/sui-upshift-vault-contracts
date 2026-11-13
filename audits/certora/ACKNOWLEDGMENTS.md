# Certora Acknowledgments

The team's response to each finding of the Certora review of the Upshift vault packages, at commit [`125cf8a`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/125cf8a91f51c17ba86a12cee1088580fbf58ec7) (29 October to 13 November 2026). Code links point to [`1b9a8ea`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443) on `develop`, the merge of PR #18.

Status:

- **Fixed:** the code changed.
- **Acknowledged, documented:** the behaviour stays and is disclosed in the package README or a runbook.
- **Acknowledged:** the behaviour stays, for the reason given.

| ID                                                                                            | Severity | Title                                                                           | Status                         | PR                                                                             |
| --------------------------------------------------------------------------------------------- | -------- | ------------------------------------------------------------------------------- | ------------------------------ | ------------------------------------------------------------------------------ |
| [M-01](#m-01-the-performance-fee-is-not-settled-per-holder)                                   | Medium   | The performance fee is not settled per holder                                   | Acknowledged, documented       | [#18](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/18) |
| [L-01](#l-01-a-sole-holder-can-ratchet-the-share-price-by-rounding)                           | Low      | A sole holder can ratchet the share price by rounding                           | Acknowledged, documented       | [#18](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/18) |
| [L-02](#l-02-the-management-fee-is-only-accrued-when-someone-charges-it)                      | Low      | The management fee is only accrued when someone charges it                      | Acknowledged, documented       | [#16](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/16) |
| [L-03](#l-03-protocoladmin-grants-and-the-initial-vault-owner-take-effect-without-acceptance) | Low      | ProtocolAdmin grants and the initial vault Owner take effect without acceptance | Fixed                          | [#18](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/18) |
| [L-04](#l-04-every-vault-entry-point-takes-the-one-shared-registry)                           | Low      | Every vault entry point takes the one shared Registry                           | Acknowledged, documented       | [#16](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/16) |
| [I-01](#i-01-the-requesters-storage-rebate-goes-to-whoever-finalizes)                         | Info     | The requester's storage rebate goes to whoever finalizes                        | Acknowledged, documented       | [#16](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/16) |
| [I-02](#i-02-public-value-constructors-are-not-version-gated)                                 | Info     | Public value constructors are not version-gated                                 | Fixed                          | [#16](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/16) |
| [I-03](#i-03-the-high-water-mark-is-stored-rounded-down)                                      | Info     | The high-water mark is stored rounded down                                      | Fixed                          | [#18](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/18) |
| [I-04](#i-04-regulated-assets-deny-listed-holders-and-recipients)                             | Info     | Regulated assets: deny-listed holders and recipients                            | Fixed in part, rest documented | [#18](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/18) |
| [I-05](#i-05-owner-changes-that-tighten-exits-take-effect-at-once)                            | Info     | Owner changes that tighten exits take effect at once                            | Fixed                          | [#18](https://github.com/upshift-protocol/sui-upshift-vault-contracts/pull/18) |

## Findings

### M-01: The performance fee is not settled per holder

- **Status:** Acknowledged, documented
- **Reason:** This is the intended design. The keeper charges the performance fee daily, right after each on-chain NAV update, so the window in which an entrant shares a gain made before joining, or a leaver escapes the fee, lasts at most a day. A holder who enters after a charge enters at the share price net of the fee.
- **Disclosure:** [Fees: what holders should know](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/README.md#fees-what-holders-should-know), in [`8cc6dbe`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/8cc6dbe194fc8b5b4f25a33c6e4fcedb82d8a428)

### L-01: A sole holder can ratchet the share price by rounding

- **Status:** Acknowledged, documented
- **Reason:** The vault does not add a virtual offset or dead shares. The ratchet needs one address to hold every share of a vault priced above par, or a vault whose supply reached zero with assets left in it. A vault launched with a seed deposit that stays in it is not affected, and `min_deposit` slows the ratchet.
- **Disclosure:** [Share price with few shares outstanding](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/README.md#share-price-with-few-shares-outstanding), in [`8cc6dbe`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/8cc6dbe194fc8b5b4f25a33c6e4fcedb82d8a428)

### L-02: The management fee is only accrued when someone charges it

- **Status:** Acknowledged, documented
- **Reason:** This is an intentional design choice. The management fee accrues only when `vault::charge_management_fee` is called; the keeper calls it before deposits and before `charge_performance_fees`. A first fix that charged it inside `charge_performance_fees` ([`29fb55a`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/29fb55a9ebbd6166a8e4e5205a07edfb34010151)) was reverted in favour of the disclosure ([`98b7fea`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/98b7feab7c2a6f4b307a160fecc4bf851d10504f)).
- **Disclosure:** [Fees](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/README.md#fees), in [`98b7fea`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/98b7feab7c2a6f4b307a160fecc4bf851d10504f)

### L-03: ProtocolAdmin grants and the initial vault Owner take effect without acceptance

- **Status:** Fixed
- **Fix:**
  - A ProtocolAdmin is proposed and then accepts: [`propose_protocol_admin`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/registry.move#L111), [`accept_protocol_admin`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/registry.move#L140).
  - The last-admin guard counts only accepted administrators: [registry.move#L32-L33](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/registry.move#L32-L33).
  - A vault's creator stays its Owner until the Owner named at creation accepts: [`accept_owner`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/vault.move#L418).
- **Commits:**
  - [`8cc6dbe`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/8cc6dbe194fc8b5b4f25a33c6e4fcedb82d8a428) (package, specs, runbooks)
  - [`4d3290d`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/4d3290d38d369bbd9322836b5f285a4d13c1027f) and [`5955287`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/5955287eb92778c2f379973818c3a0a6dd7074f6) (scripts and runbook tests)

### L-04: Every vault entry point takes the one shared Registry

- **Status:** Acknowledged, documented
- **Reason:** No code change. Congestion delays transactions; it moves no funds. The incident runbook tells the Owner to send a cancelled pause again well above the reference gas price.
- **Disclosure:** [incident-response.md](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/docs/runbooks/incident-response.md), in [`fe7b90f`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/fe7b90f9f0f353dd060429fc6619ed1a0db7dada)

### I-01: The requester's storage rebate goes to whoever finalizes

- **Status:** Acknowledged, documented
- **Reason:** This is intentional. Anyone can process a redemption on chain: when no finalizer is named, and for any request one day after it becomes eligible. The account that finalizes receives the storage rebate as its reward. A batch of finalizations still fails as a whole.
- **Disclosure:** [Queued withdrawals](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/README.md#queued-withdrawals), in [`ab67c11`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/ab67c11a6838863dd74d838570595966df36d975)

### I-02: Public value constructors are not version-gated

- **Status:** Fixed
- **Fix:** As Certora suggested, the version-gated vault calls that consume these values check the fee parameters and recipients again: [vault.move#L285-L286](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/vault.move#L285-L286), [`assert_fee_recipients`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/vault.move#L1605).
- **Commit:** [`535483a`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/535483a1160b62149b44b5e9791696cb2f41c37d)

### I-03: The high-water mark is stored rounded down

- **Status:** Fixed
- **Fix:** The vault stores the high-water mark rounded up, so a later charge never takes a gain that was already charged: [fees.move#L292](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/fees.move#L292), [`share_price_rounded_up`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/share_math.move#L56). No minimum-decimals rule was added.
- **Commit:** [`8cc6dbe`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/8cc6dbe194fc8b5b4f25a33c6e4fcedb82d8a428)

### I-04: Regulated assets: deny-listed holders and recipients

- **Status:** Fixed in part, rest documented
- **Reason:** The vault does not restrict regulated assets on chain. Of the three paths:
  - **Denied subaccount (fixed):** `operator_withdraw` takes the system deny list (`0x403`) and aborts before sending capital to a denied subaccount: [vault.move#L686-L689](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/vault.move#L686-L689). It also aborts while the issuer pauses the asset, since the capital could not come back.
  - **Denied payout address:** the request owner cancels and requests again to another address. This was already possible.
  - **Denied fee recipient:** the Owner replaces the recipient list. This was already possible.
- **Disclosure:** [Regulated assets](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/README.md#regulated-assets)
- **Commits:** [`8cc6dbe`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/8cc6dbe194fc8b5b4f25a33c6e4fcedb82d8a428) (deny-list check), [`a48b39b`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/a48b39ba6647c5ae19c6c084d9c0d28a35b02961) (issuer pause)

### I-05: Owner changes that tighten exits take effect at once

- **Status:** Fixed
- **Fix:** Each withdrawal request records `max_withdrawal_amount` when it is created, as it already did for its cooldown and fulfillment window. Open requests keep the terms of their creation: [withdrawal.move#L45](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/sources/withdrawal.move#L45).
- **Disclosure:** [Queued withdrawals](https://github.com/upshift-protocol/sui-upshift-vault-contracts/blob/1b9a8ea56e0ee8bc0dd998f217df36fe4f54e443/packages/upshift_vault/README.md#queued-withdrawals)
- **Commit:** [`8cc6dbe`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/8cc6dbe194fc8b5b4f25a33c6e4fcedb82d8a428)

## Follow-up findings

Certora's review of the fixes raised further minor findings. Their responses are added here once agreed with Upshift.
