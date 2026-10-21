# sui-upshift-vault-contracts

Sui Move contracts for Upshift single-asset vaults, with a separately published share currency for each vault.

## Repository guide

| Directory                         | Purpose                                                                                                                    | Documentation                                                                                                                                                        |
| --------------------------------- | -------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `packages/upshift_vault`          | Core Registry, roles, accounting primitives and vault interfaces.                                                          | [Core package README](packages/upshift_vault/README.md) — modules, vault flows, authorization, upgrades, build and unit tests.                                       |
| `packages/upshift_share_template` | Per-vault share-currency template; Move package name `upshift_share`.                                                      | [Share template README](packages/upshift_share_template/README.md) — metadata, capabilities, creation flow, build and unit tests.                                    |
| `specs`                           | Formal specifications of the core package for the Sui Prover; not published.                                               | [Specifications README](specs/README.md) — what is proven and assumed, how to run the prover.                                                                        |
| `scripts`                         | External-package compilation checks, disposable local-network integration tests and the runbooks' `Published.toml` filter. | [Scripts README](scripts/README.md) — what each script checks and how to run it.                                                                                     |
| `docs/runbooks`                   | Operating procedures for the MPC signers.                                                                                  | [Runbooks README](docs/runbooks/README.md) — initial publish, vault creation, upgrade, routine operations, incident response and the records kept in `deployments/`. |

Build and test commands are maintained in each component README. Its command examples run from the repository root.

## Formatting

[Prettier](https://prettier.io/) with the [Move plugin](https://www.npmjs.com/package/@mysten/prettier-plugin-move) formats the Move sources, scripts, Markdown and workflow files, as [.prettierrc.json](.prettierrc.json) configures. [.prettierignore](.prettierignore) lists what it skips beyond `.gitignore`: files the Sui CLI writes, the runbooks' records and the prover specifications, whose syntax the plugin cannot parse. CI fails on any file that is not formatted.

Use Node.js 22 or newer. No npm install is needed. Before each commit, run from the repository root:

```sh
npx --yes --package prettier@3.9.9 --package @mysten/prettier-plugin-move@0.4.0 -- prettier-move --write .
```

CI runs the same command with `--check` in place of `--write`, at the versions pinned in [ci.yml](.github/workflows/ci.yml).
