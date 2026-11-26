# Security policy

## Reporting a vulnerability

Do not open a public issue, pull request or discussion for a vulnerability.

Email it to [security@augustdigital.io](mailto:security@augustdigital.io), or report it privately through GitHub: on this repository's **Security** tab, choose **Report a vulnerability**. Include:

- the affected package, module and function, and the commit or published package ID;
- a description of the issue and its impact, such as loss of funds, a wrong share price or a bypassed role;
- steps or a Move test that reproduce it.

We acknowledge each report, keep the reporter informed while we fix it, and credit the reporter in the disclosure unless they ask not to be named.

## Scope

In scope: the Move packages in [`packages/`](packages), as published on Sui mainnet and testnet, and this repository's code at the head of `develop`.

Out of scope: the dependencies this repository pins (report those to their maintainers), frontends and off-chain services, and findings that need any privileged role holder (a vault role, a protocol role or the UpgradeCap holder) to be compromised, unless the role can act beyond what [the core package README](packages/upshift_vault/README.md) documents that role can do.

## Disclosure

An incident that materially affects user funds, protocol solvency or access control is disclosed publicly within 72 hours, and its post-mortem is published within 14 days ([incident response](docs/runbooks/incident-response.md#communication)).
