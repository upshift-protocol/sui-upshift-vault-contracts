# sui-upshift-vault-contracts

Sui Move contracts for Upshift single-asset vaults, with a separately published share currency for each vault.

## Repository guide

| Directory                         | Purpose                                                                                                                    | Documentation                                                                                                                                                                           |
| --------------------------------- | -------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `packages/upshift_vault`          | Core Registry, roles, accounting primitives and vault interfaces.                                                          | [Core package README](packages/upshift_vault/README.md): modules, vault flows, authorization, upgrades, build and unit tests.                                                           |
| `packages/upshift_share_template` | Per-vault share-currency template; each vault renames its package, module and type.                                        | [Share template README](packages/upshift_share_template/README.md): metadata, capabilities, creation flow, build and unit tests.                                                        |
| `packages/<module>`               | Each vault's share package, copied from the template; its `Published.toml` records each network.                           | [Vault creation runbook](docs/runbooks/create-vault.md)                                                                                                                                 |
| `specs`                           | Formal specifications of the core package for the Sui Prover; not published.                                               | [Specifications README](specs/README.md): what is proven and assumed, how to run the prover.                                                                                            |
| `scripts`                         | External-package compilation checks, disposable local-network integration tests and the runbooks' `Published.toml` filter. | [Scripts README](scripts/README.md): what each script checks and how to run it.                                                                                                         |
| `docs/runbooks`                   | Operating procedures for the role holders.                                                                                 | [Runbooks README](docs/runbooks/README.md): initial publish, vault creation, upgrade, routine operations, settings and roles, incident response and the records kept in `deployments/`. |
| `audits`                          | Security reviews and the audit coverage of the dependencies.                                                               | [Audits README](audits/README.md): reports and dependency coverage.                                                                                                                     |

Build and test commands are maintained in each component README. Its command examples run from the repository root.

## Mainnet deployment

The core package was published from commit `ec31217`. [`deployments/mainnet/core`](deployments/mainnet/core) holds the transaction records.

| Item                     | Value                                                                                                                                                                         |
| ------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Core package (v1)        | [`0x84456b9b6500a638779ed4e92d7aea6cbd95f7105907262b79c78861944e8188`](https://suiscan.xyz/mainnet/object/0x84456b9b6500a638779ed4e92d7aea6cbd95f7105907262b79c78861944e8188) |
| MVR name                 | `@upshiftfinance/vault`                                                                                                                                                       |
| Registry                 | `0x48a2dd8e80d36ab9a719eca6b97b7ef9eaf074fdf8406c808186c7e3b7bd9173`                                                                                                          |
| UpgradeCap               | `0x50e166288222a214e4a5ed84a7ac9fa39616633adc0c7457c994c075e0fa3002`                                                                                                          |
| Protocol admin (`ADMIN`) | `0x4afd822760e98f3738a99e15456dad6663b3857ab5e5772a471d838c534231fa`                                                                                                          |
| Source verification      | Verified on Suiscan.                                                                                                                                                          |

The published source is the tag [`release/mainnet/v1`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/tree/release/mainnet/v1). Verify the package against that tag, not against `main`: the package's abort codes hold source line numbers, so the comment lines that `main` has gained since change the bytecode a build produces. The Move Registry names commit `cb101c8` as the source of version 1: it is the tag's source plus `Published.toml`, which a package needs in order to depend on `@upshiftfinance/vault` by name.

`ADMIN` holds the ProtocolAdminRole and the UpgradeCap. It is an MPC wallet whose approval policy requires 2 of 3 approvers before it signs. On chain it is one address with one key, as the [initial publish runbook](docs/runbooks/initial-publish.md) describes.

## Formatting

[Prettier](https://prettier.io/) with the [Move plugin](https://www.npmjs.com/package/@mysten/prettier-plugin-move) formats the Move sources, scripts, Markdown and workflow files, as [.prettierrc.json](.prettierrc.json) configures. [.prettierignore](.prettierignore) lists what it skips beyond `.gitignore`: files the Sui CLI writes, the runbooks' records and the prover specifications, whose syntax the plugin cannot parse. CI fails on any file that is not formatted.

Use Node.js 22 or newer. No npm install is needed. Before each commit, run from the repository root:

```sh
npx --yes --package prettier@3.9.9 --package @mysten/prettier-plugin-move@0.4.0 -- prettier-move --write .
```

CI runs the same command with `--check` in place of `--write`, at the versions pinned in [ci.yml](.github/workflows/ci.yml).

## Security

Report vulnerabilities privately, as [SECURITY.md](SECURITY.md) describes. To contribute, see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Business Source License 1.1; see [LICENSE](LICENSE). The Licensed Work converts to the Apache License, Version 2.0 on the change date the license specifies.
