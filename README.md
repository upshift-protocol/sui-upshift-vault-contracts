# sui-upshift-vault-contracts

Sui Move vault foundations and asset/function interfaces for Upshift.

## Packages

- `packages/upshift_vault`: core vault package.
- `packages/upshift_share_template`: share package template, published separately for each vault. Its package name is `upshift_share`.

The `versioning`, `roles` and `auth` modules are implemented, along with share currency creation in the share template. The remaining core modules contain interface stubs with bare `abort`. The core Registry initializer still aborts, so the core package cannot be published successfully yet.

Coin and PAS shares use the same vault, ledger, fee and withdrawal types. PAS is pinned to commit `3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be`.

PAS interfaces are included in this package. Whether PAS is included in the Phase 1 release remains undecided.

Create vault inputs with `vault_config::new`, then pass the returned `VaultConfig` to the Coin or PAS creation interface. `vault.move` owns the vault state and is organized by creation, governance, capital, fees, user flows and reads.

Comments in stubbed modules describe intended behavior. Unused-field and selected unused-type/function warnings are allowed while those bodies are stubs.

## Share creation

Set the template metadata and match `DECIMALS` to the deposit asset before publishing a share package per vault. After publishing, call `share::create_share` with the shared CoinRegistry in a PTB. It registers and shares the Currency, and returns `TreasuryCap<SHARE>` and `MetadataCap<SHARE>` with zero initial supply. Pass the returned capabilities into vault creation or transfer them to their intended custodian. Creation is currently public: the first caller obtains both capabilities. Creation authorization, publishing authority and production capability custody must be confirmed before production use.

## Build

```sh
sui move --warnings-are-errors build --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors build --path packages/upshift_share_template --build-env testnet
```

## Test

```sh
sui move --warnings-are-errors test --path packages/upshift_vault --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_share_template --build-env testnet
python3 scripts/check_auth_types.py
python3 scripts/test_share_publish.py
```

The authorization script builds temporary external packages to check visibility, Scope/Role separation and non-copyable/non-storable proofs. The publish script uses temporary genesis accounts and an explicit local client config, then shuts down its local network. It verifies two independent share currencies, metadata and capability references, and mint/burn supply changes. Neither script uses the user's wallet or a public Sui network.
