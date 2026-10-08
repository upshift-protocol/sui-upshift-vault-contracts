# upshift_share_template

Per-vault share-currency template. The Move package name is `upshift_share`, as declared in [Move.toml](Move.toml). Publish a separate copy for each vault to obtain its own `SHARE` type, TreasuryCap and MetadataCap.

Currency creation is implemented. The [core package](../upshift_vault/README.md) creates Coin vaults from the returned capabilities; PAS vault creation remains a stub.

## Types and public API

[sources/share.move](sources/share.move) defines:

| Type / function | Purpose |
|---|---|
| `SHARE` | Module-bound share-currency type with `key`, required by CoinRegistry's creation API. |
| `ShareCreatorCap` | Transferable, one-use creation authority issued to the publisher by `init`. |
| `create_share(cap, registry, ctx)` | Consume ShareCreatorCap, register/finalize Currency and return `(TreasuryCap<SHARE>, MetadataCap<SHARE>)`. |

Publishing creates ShareCreatorCap, rather than immediately creating the currency. Its holder can call `create_share` with the shared Sui CoinRegistry. The call consumes the creator capability, shares Currency and returns both capabilities with zero initial supply. Because this call shares Currency, later commands in the same PTB cannot read it. Vault creation reads Currency, so transfer the returned capabilities to the address that will create the vault in a later transaction.

TreasuryCap controls mint/burn; MetadataCap authorizes metadata operations. Currency exposes their object-ID references. The template itself implements currency creation, not Vault accounting or PAS policy setup.

## Configure a template

Set these constants in [sources/share.move](sources/share.move) before publishing:

| Constant | Current template value | Configuration |
|---|---|---|
| `DECIMALS` | `9` | Match the vault's deposit asset decimals. |
| `SYMBOL` | `UPSHARE` | Choose the vault share symbol. |
| `NAME` | `Upshift Share` | Choose its display name. |
| `DESCRIPTION` | `Upshift vault share currency` | Describe the vault share. |
| `URL` | `https://example.com/icon.png` | Replace the placeholder icon URL. |

Decimals and symbol are selected at registration. The publisher/capability custodian must be chosen before production publication; production custody remains an open requirement in the local design.

## Creation flow

1. Configure and publish the vault-specific share package. `init` transfers ShareCreatorCap to the publisher.
2. In a later PTB, the cap holder calls `share::create_share` with ShareCreatorCap and CoinRegistry.
3. Currency is registered and shared; ShareCreatorCap is deleted. The call returns TreasuryCap and MetadataCap with zero share supply.
4. Transfer both capabilities to the address that will create the vault. In a later transaction it passes them, together with the shared Currency, to vault creation in the core package. Creation aborts if any share was minted in the meantime.

Each separately published package has a distinct share type. No shared core Registry is created by this template, and the template has no dependency on `upshift_vault`.

## Build and test

Use the Sui CLI and run these commands from the repository root:

```sh
sui move --warnings-are-errors build --path packages/upshift_share_template --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_share_template --build-env testnet
```

[tests/share_tests.move](tests/share_tests.move) contains the Move unit tests. The real local-network publish test verifies two independent currencies, metadata/capability references and mint/burn supply changes; see [scripts/README.md](../../scripts/README.md#test_share_publishmjs).
