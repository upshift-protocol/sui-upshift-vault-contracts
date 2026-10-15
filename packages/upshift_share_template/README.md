# upshift_share_template

Per-vault share-currency template. The Move package name is `upshift_share`, as declared in [Move.toml](Move.toml). Publish a separate copy for each vault to obtain its own `SHARE` type, TreasuryCap and MetadataCap.

Currency creation is implemented. The corresponding Vault creation/entry operations in the [core package](../upshift_vault/README.md) remain stubs.

## Types and public API

[sources/share.move](sources/share.move) defines:

| Type / function | Purpose |
|---|---|
| `SHARE` | Module-bound share-currency type with `key`, required by CoinRegistry's creation API. |
| `ShareCreatorCap` | Transferable, one-use creation authority issued to the publisher by `init`. |
| `create_share(cap, registry, ctx)` | Consume ShareCreatorCap, register/finalize Currency and return `(TreasuryCap<SHARE>, MetadataCap<SHARE>)`. |

Publishing creates ShareCreatorCap, rather than immediately creating the currency. Its holder can call `create_share` with the shared Sui CoinRegistry. The call consumes the creator capability, shares Currency and returns both capabilities with zero initial supply. Those returned capabilities can be passed onward in the same PTB or transferred to their intended custodian.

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
4. Pass both capabilities to Vault creation when that core operation is implemented, or transfer them to the chosen custodian.

Each separately published package has a distinct share type. No shared core Registry is created by this template, and the template has no dependency on `upshift_vault`.

## Build and test

Use the Sui CLI and run these commands from the repository root:

```sh
sui move --warnings-are-errors build --path packages/upshift_share_template --build-env testnet
sui move --warnings-are-errors test --path packages/upshift_share_template --build-env testnet
```

[tests/share_tests.move](tests/share_tests.move) contains the Move unit tests. The real local-network publish test verifies two independent currencies, metadata/capability references and mint/burn supply changes; see [scripts/README.md](../../scripts/README.md#test_share_publishmjs).
