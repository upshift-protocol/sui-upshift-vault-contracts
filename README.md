# sui-upshift-vault-contracts

Sui Move asset and function interfaces for Upshift vaults.

## Packages

- `packages/upshift_vault`: core vault package.
- `packages/upshift_share_template`: share package template, published separately for each vault. Its package name is `upshift_share`.

All function bodies, including initializers and getters, use bare `abort`. These packages define interfaces only and cannot be published successfully yet.

Coin and PAS shares use the same vault, ledger, fee and withdrawal types. PAS is pinned to commit `3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be`.

PAS interfaces are included in this package. Whether PAS is included in the Phase 1 release remains undecided.

Create vault inputs with `vault_config::new`, then pass the returned `VaultConfig` to the Coin or PAS creation interface. `vault.move` owns the vault state and is organized by creation, governance, capital, fees, user flows and reads.

Comments describe intended behavior, not implemented checks. Unused-field and selected unused-type/function warnings are allowed while bodies are stubs.

## Build

```sh
sui move --warnings-are-errors build --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors build --path packages/upshift_share_template --build-env testnet
```
