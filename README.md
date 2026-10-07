# sui-upshift-vault-contracts

Sui Move contracts for Upshift single-asset vaults, with shared accounting for Coin and PAS shares and a separately published share currency for each vault.

The protocol Registry, authorization and lower-level accounting modules are implemented. Vault operations and Coin/PAS entry bodies are still interface stubs; publishing the foundations does not provide an operational vault.

## Repository guide

| Directory | Purpose | Documentation |
|---|---|---|
| `packages/upshift_vault` | Core Registry, roles, accounting primitives and vault interfaces. | [Core package README](packages/upshift_vault/README.md) — module status, authorization, upgrades, build and unit tests. |
| `packages/upshift_share_template` | Per-vault share-currency template; Move package name `upshift_share`. | [Share template README](packages/upshift_share_template/README.md) — metadata, capabilities, creation flow, build and unit tests. |
| `scripts` | External-package compilation checks and disposable local-network integration tests. | [Scripts README](scripts/README.md) — each script's checks, requirements, execution and cleanup. |

Build and test commands are maintained in each component README. Its command examples run from the repository root.

## Local design documentation

[docs/README.md](docs/README.md) identifies the current requirements/design document, API details and historical implementation plans. These local documents are excluded from Git through `.git/info/exclude`.
