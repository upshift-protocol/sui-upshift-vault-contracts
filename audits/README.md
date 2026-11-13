# Audits

Security reviews of the Upshift vault packages, `packages/upshift_vault` and `packages/upshift_share_template`, and the team's response to each finding.

| Auditor    | Scope                                                                                                                                                                         | Report                                                                    | Response                                                   |
| ---------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------- | ---------------------------------------------------------- |
| Certora    | Both packages at [`125cf8a`](https://github.com/upshift-protocol/sui-upshift-vault-contracts/commit/125cf8a91f51c17ba86a12cee1088580fbf58ec7), 29 October to 13 November 2026 | [`certora/`](certora/): the final report is added once it is issued       | [`certora/ACKNOWLEDGMENTS.md`](certora/ACKNOWLEDGMENTS.md) |
| Asymptotic | To be added with the report                                                                                                                                                   | [`asymptotic/`](asymptotic/): the final report is added once it is issued | Added with the report                                      |

## Dependencies

The packages depend on the Sui framework (`Sui`, `MoveStdlib`) and on two packages of Mysten's Permissioned Asset Standard, pinned at [`3219d60`](https://github.com/MystenLabs/pas/tree/3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be):

| Dependency                                                                                                             | Used for                                     | Audit coverage                                                                                                                |
| ---------------------------------------------------------------------------------------------------------------------- | -------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------- |
| `Sui`, `MoveStdlib`                                                                                                    | The framework                                | Part of the Sui framework                                                                                                     |
| `pas` ([`packages/pas`](https://github.com/MystenLabs/pas/tree/3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be/packages/pas)) | Permissioned shares in PAS vaults            | Audited by Asymptotic and OtterSec; reports in the [PAS repository](https://github.com/MystenLabs/pas/tree/main), being added |
| `ptb` ([`packages/ptb`](https://github.com/MystenLabs/pas/tree/3219d60cadfa6a82e0df0ef5ebf351fe0c7f82be/packages/ptb)) | The PTB templates that PAS approvals resolve | Audited by Asymptotic and OtterSec; reports in the [PAS repository](https://github.com/MystenLabs/pas/tree/main), being added |

The Certora review covers how the vault uses PAS (`pas_entry.move`, `pas_state.move`), not the PAS packages themselves.
