# sui-upshift-vault-contracts

Sui Move contract skeleton for Upshift vaults.

## Packages

- `packages/upshift_vault`: core vault package.
- `packages/upshift_share_template`: share package template, published separately for each vault. Its package name is `upshift_share`.

Source files currently contain module declarations only. Coin and PAS entry modules are placeholders pending selection of the share design; no PAS dependency is included.

## Build

```sh
sui move build --path packages/upshift_vault --build-env testnet
sui move build --path packages/upshift_share_template --build-env testnet
```
