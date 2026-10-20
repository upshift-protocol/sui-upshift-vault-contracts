# sui-upshift-vault-contracts

Sui Move contracts for Upshift single-asset vaults, with a separately published share currency for each vault.

## Repository guide

| Directory | Purpose | Documentation |
|---|---|---|
| `packages/upshift_vault` | Core Registry, roles, accounting primitives and vault interfaces. | [Core package README](packages/upshift_vault/README.md) — modules, vault flows, authorization, upgrades, build and unit tests. |
| `packages/upshift_share_template` | Per-vault share-currency template; each vault renames its package, module and type. |
| `packages/<module>` | Each vault's share package, copied from the template; its `Published.toml` records each network. | [Vault creation runbook](docs/runbooks/create-vault.md) | [Share template README](packages/upshift_share_template/README.md) — metadata, capabilities, creation flow, build and unit tests. |
| `specs` | Formal specifications of the core package for the Sui Prover; not published. | [Specifications README](specs/README.md) — what is proven and assumed, how to run the prover. |
| `scripts` | External-package compilation checks, disposable local-network integration tests and the runbooks' `Published.toml` filter. | [Scripts README](scripts/README.md) — what each script checks and how to run it. |
| `docs/runbooks` | Operating procedures for the role holders. | [Runbooks README](docs/runbooks/README.md) — initial publish, vault creation, upgrade, routine operations, settings and roles, incident response and the records kept in `deployments/`. |

Build and test commands are maintained in each component README. Its command examples run from the repository root.
