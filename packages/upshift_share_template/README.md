# upshift_share_template

Per-vault share-currency template. Publish a separate copy for each vault to obtain its own share type, TreasuryCap and MetadataCap. The package and module `upshift_share::share` and the type `SHARE` are placeholders: each copy, such as `packages/upusdc`, takes the vault's names, so that its type reads `<package ID>::upusdc::UPUSDC`. The [vault creation runbook](../../docs/runbooks/create-vault.md#1-prepare-the-share-package) makes the copy.

## Types and public API

[sources/share.move](sources/share.move) defines:

| Type / function                    | Purpose                                                                                                    |
| ---------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `SHARE`                            | Module-bound share-currency type with `key`, required by CoinRegistry's creation API.                      |
| `ShareCreatorCap`                  | Transferable, one-use creation authority issued to the publisher by `init`.                                |
| `create_share(cap, registry, ctx)` | Consume ShareCreatorCap, register/finalize Currency and return `(TreasuryCap<SHARE>, MetadataCap<SHARE>)`. |

Publishing creates ShareCreatorCap, rather than immediately creating the currency. Its holder can call `create_share` with the shared Sui CoinRegistry. The call consumes the creator capability, shares Currency and returns both capabilities with zero initial supply.

TreasuryCap controls mint/burn; MetadataCap authorizes metadata operations. Currency exposes their object-ID references. The template itself implements currency creation, not Vault accounting.

## Configure a template

Set these constants in [sources/share.move](sources/share.move) before publishing:

| Constant      | Current template value         | Configuration                             |
| ------------- | ------------------------------ | ----------------------------------------- |
| `DECIMALS`    | `9`                            | Match the vault's deposit asset decimals. |
| `SYMBOL`      | `UPSHARE`                      | Choose the vault share symbol.            |
| `NAME`        | `Upshift Share`                | Choose its display name.                  |
| `DESCRIPTION` | `Upshift vault share currency` | Describe the vault share.                 |
| `URL`         | `https://example.com/icon.png` | Replace the placeholder icon URL.         |

Decimals and symbol are selected at registration. Choose the publisher and capability custodian before production publication.

## Creation flow

1. Configure and publish the vault-specific share package. `init` transfers ShareCreatorCap to the publisher.
2. In a later PTB, the cap holder calls the copy's `create_share` with ShareCreatorCap and CoinRegistry.
3. Currency is registered and shared; ShareCreatorCap is deleted. The call returns TreasuryCap and MetadataCap with zero share supply.
4. Transfer both capabilities to the vault creator. Vault creation in the [core package](../upshift_vault/README.md) reads the shared Currency, so it runs in a later transaction, and aborts if any share was minted in between.

Each separately published package has a distinct share type. No shared core Registry is created by this template, and the template has no dependency on `upshift_vault`.

The [vault creation runbook](../../docs/runbooks/create-vault.md) gives the commands. It publishes the share package immutable, so no UpgradeCap remains for it. The name, description and icon stay changeable through the vault; symbol and decimals are fixed in any case.

## Build and test

Use the Sui CLI and run these commands from the repository root:

```sh
sui move --warnings-are-errors build --path packages/upshift_share_template --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_share_template --build-env testnet
```

[tests/share_tests.move](tests/share_tests.move) contains the Move unit tests. They check the template's own constants.
