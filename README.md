# sui-upshift-vault-contracts

Sui Move contracts for Upshift single-asset vaults, with a separately published share currency for each vault.

## Repository guide

| Directory | Purpose | Documentation |
|---|---|---|
| `packages/upshift_vault` | Core Registry, roles, accounting primitives and vault interfaces. | [Core package README](packages/upshift_vault/README.md) — modules, vault flows, authorization, upgrades, build and unit tests. |
| `packages/upshift_share_template` | Per-vault share-currency template; Move package name `upshift_share`. | [Share template README](packages/upshift_share_template/README.md) — metadata, capabilities, creation flow, build and unit tests. |
| `packages/upshift_vault_specs`, `packages/upshift_vault_ledger_specs` | Formal specifications of the core package for the Sui Prover; not published. | [Specifications README](packages/upshift_vault_specs/README.md) — what is proven and assumed, how to run the prover. |
| `scripts` | External-package compilation checks and disposable local-network integration tests. | [Scripts README](scripts/README.md) — what each script checks and how to run it. |

Build and test commands are maintained in each component README. Its command examples run from the repository root.
