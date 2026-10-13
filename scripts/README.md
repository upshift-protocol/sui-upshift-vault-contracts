# Verification scripts

These scripts complement the packages' Move unit tests with external-package compilation checks and real publish/upgrade transactions on disposable local Sui networks.

## Requirements and execution

Use Node.js 22 or newer and the Sui CLI available on `PATH`. The scripts use only Node.js built-in modules; no npm install is needed. Run these commands from the repository root:

```sh
node scripts/check_auth_types.mjs
node scripts/test_share_publish.mjs
node scripts/test_registry_publish.mjs
node scripts/test_coin_vault.mjs
```

Each successful check prints `PASS`. A failed assertion or command makes the script fail. The publish tests use temporary package copies, genesis accounts and an explicit local client configuration. They do not submit transactions to a public Sui network or use the user's wallet.

## Scripts

| File | Purpose | Starts a local network? |
|---|---|---|
| [check_auth_types.mjs](check_auth_types.mjs) | Check visibility, authorization types and creation-input abilities by compiling temporary external Move packages. | No |
| [test_share_publish.mjs](test_share_publish.mjs) | Publish two share templates and verify currency creation, capabilities, metadata and mint/burn. | Yes |
| [test_registry_publish.mjs](test_registry_publish.mjs) | Publish/upgrade the core package and verify Registry roles, events and compatibility-version retirement. | Yes |
| [test_coin_vault.mjs](test_coin_vault.mjs) | Create a Coin vault from published share templates, then deposit, redeem, queue withdrawals, move capital and charge fees. | Yes |
| [lib/sui_localnet.mjs](lib/sui_localnet.mjs) | Shared command execution, package copying, local-network setup and cleanup helpers. Imported by the scripts; not a standalone test. | When `withLocalNetwork` is called |

### check_auth_types.mjs

Creates 23 temporary external-package cases, builds each with `sui move --warnings-are-errors build`, and checks either successful compilation or the expected compiler error code.

- Public Registry authorization issuance and reading an Auth address compile.
- External callers cannot access Registry's UID accessor/private fields or forge Auth through its constructor/private fields.
- VaultCreator authorization and authorization with a different Scope cannot manage protocol roles.
- Different Auth Scope/Role types cannot be substituted for one another; Auth cannot be copied or stored.
- External packages can construct and return VaultParams using FeeParams, but cannot put either parameter type in a storable value.
- Vault creation compiles for a share type with `key` and not for a one-time-witness type, which a legacy currency has.
- A price read compiles with the Registry as an argument. The price and fee calculations, the allow-list setter and the request escrow are closed to external callers, and a WithdrawalRequest cannot be stored in another object.

The temporary packages are removed afterward. This is a compiler-boundary check; runtime role membership is covered by Move unit tests and the Registry publish test.

### test_share_publish.mjs

Uses the [share template](../packages/upshift_share_template/README.md) on a disposable local network and verifies:

1. Publication gives the publisher one ShareCreatorCap without immediately creating Currency, TreasuryCap or MetadataCap.
2. A PTB calls `create_share`, consumes ShareCreatorCap, shares Currency and returns TreasuryCap/MetadataCap to the sender.
3. Initial supply is zero; decimals, metadata and capability-ID references match the template.
4. Minting 123 units creates a Coin and raises supply to 123; burning it deletes the Coin and returns supply to zero.
5. Publishing a second template produces a distinct Share type, Currency and capabilities.

The metadata assertions use the template's current constants. Update the assertions if those template defaults change.

### test_registry_publish.mjs

Uses the [core package](../packages/upshift_vault/README.md) on a disposable local network and verifies:

- Publication creates a shared Registry with one ProtocolAdmin, no protocol Owner, minimum compatibility marker 1 and the expected RoleGranted event. The publisher has no VaultCreator authorization until it is explicitly granted.
- Creator grants/revocations change authorization and emit events only when membership changes. Revoking the last ProtocolAdmin aborts.
- A temporary source copy changes the compatibility marker from 1 to 2 and is actually upgraded using its UpgradeCap. The upgrade preserves Registry and leaves both versions usable until retirement.
- An address holding no Admin role can call `retire_older_versions` through the new package. The minimum becomes 2 and the expected MinVersionRaised event is emitted.
- Repeating retirement emits no additional event. The old package rejects authorization and version-checked operations; the new package remains usable.

The repository's source files are not edited by the upgrade test. Its replacement of the marker assumes the current macro body is `1`.

### test_coin_vault.mjs

Publishes the core package and three share templates on a disposable local network, using one template as the deposit asset. It verifies:

- Vault creation in a transaction after `create_share`: both capabilities become the vault's children, and VaultCreated and RoleGranted are emitted.
- A deposit at par and a full instant redemption, including the fee left in the vault and the Deposited and Redeemed events. A second redemption of 333,333 shows the fee rounding up.
- Creation aborts with `ENonzeroShareSupply` for a share currency with supply already minted.
- With the queue attached, instant redemption aborts and requests escrow shares. A third party finalizes a request to the payout's address balance, and the owner cancels another.
- While the vault is paused, deposits and finalization abort.
- The Operator deploys idle capital to a registered subaccount's address balance and reports a gain within the bound. The Owner deregisters the subaccount while the capital is out, and the Operator then returns it. A deployment to an unregistered address, a return above deployed AUM and a report above the bound all abort.
- The Owner sets the fee recipients and the performance rate. An address with no role then collects the fee pool and charges the performance fee, and each recipient's address balance grows by its share. A recipient list naming the vault and a second charge on the same gain abort.
- A scheduled management-fee change aborts before its delay has passed, and its event carries the expiry 14 days after the ready time. Executing it charges the time so far at the old rate, and later charges use the new rate.
- The Owner grants the Operator role to a second address and revokes it. That address gets Operator authorization only in between.
- The Owner changes the limits and the minimum deposit. A per-call cap of zero aborts, and so do deposits outside the new values.
- With a cooldown set, a new request cannot be finalized until the Operator brings it forward. The Owner also updates the share's name, description and icon.
- The Owner nominates a second address, which accepts. The previous Owner then gets no authorization.

## Shared local-network helpers

[lib/sui_localnet.mjs](lib/sui_localnet.mjs) provides:

- `ROOT`, command execution with argument arrays and timeouts, and lookups for an exact created object, a published package, emitted events and a second genesis address.
- Package copying that excludes `build` and `Published.toml`.
- Temporary genesis/key/client configuration, an available localhost RPC port, node startup and readiness checks.
- Client calls that assert successful transaction effects, plus `reject` checks for the exact expected `module::EConstant` abort.
- Node shutdown and temporary-file cleanup after success or failure, with SIGINT/SIGTERM handlers for interrupted publish tests.

Publish/upgrade calls skip dependency verification only in these disposable tests because the CLI's genesis framework can differ from the revision pinned by Move.lock. `--build-env testnet` selects the build environment; transaction clients still explicitly target the temporary local network.

For package build commands and Move unit tests, see the [core README](../packages/upshift_vault/README.md#build-and-test) and [share-template README](../packages/upshift_share_template/README.md#build-and-test).
