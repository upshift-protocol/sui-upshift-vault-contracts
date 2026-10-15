# Verification scripts

The Move unit tests cover what each call computes and when it aborts. These scripts cover what they cannot: building against the package from another package, and real transactions on a disposable local Sui network.

Use Node.js 22 or newer, and the Sui CLI on `PATH`. No npm install is needed. Run from the repository root:

```sh
node scripts/check_auth_types.mjs
node scripts/test_coin_vault.mjs
node scripts/test_registry_publish.mjs
```

Each check prints `PASS`; a failure exits nonzero. The local-network tests use temporary package copies and keys, never the user's wallet or a public network.

| Script | Checks | Local network |
|---|---|---|
| [check_auth_types.mjs](check_auth_types.mjs) | Visibility and abilities that keep authorization, creation inputs and withdrawal requests inside the package. | No |
| [test_coin_vault.mjs](test_coin_vault.mjs) | The PTBs a holder's front end builds: deposit, instant redemption, and a withdrawal request shared, finalized to an address balance and cancelled. | Yes |
| [test_registry_publish.mjs](test_registry_publish.mjs) | A real publish and upgrade of the core package: the Registry carries over, both versions run until retirement, and the earlier one then aborts. | Yes |
